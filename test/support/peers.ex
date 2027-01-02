defmodule Sacrum.Peers do
  @moduledoc """
  Authenticated daemon and observer clients for scenarios that drive real
  orchestration. Each peer uses its own credential for its socket and its
  GraphQL requests. Channel pushes reach the calling process as
  `Phoenix.Socket.Message` structs whose topic identifies the peer.
  """

  import ExUnit.Assertions
  import Phoenix.ChannelTest
  import Phoenix.ConnTest, only: [build_conn: 0, json_response: 2, post: 3]
  import Plug.Conn, only: [put_req_header: 3]

  alias Sacrum.{Accounts, Auth}
  alias SacrumWeb.UserSocket

  @endpoint SacrumWeb.Endpoint

  defmodule Daemon do
    @moduledoc false
    @enforce_keys [:id, :location_id, :token]
    defstruct [:id, :location_id, :token, :channel, sequence: 0]
  end

  defmodule Observer do
    @moduledoc false
    @enforce_keys [:token, :topic]
    defstruct [:token, :topic, :channel]
  end

  @type peer :: %Daemon{} | %Observer{}

  @doc "Enrolls a daemon at its own location with an optional slot limit."
  @spec enroll(binary(), pos_integer() | nil) :: %Daemon{}
  def enroll(user_id, limit \\ nil) do
    {:ok, daemon, bootstrap} = Accounts.Daemons.create(user_id)
    location = Ecto.UUID.generate()

    {:ok, _, pair} =
      Accounts.Daemons.exchange_bootstrap(daemon.id, bootstrap, location_id: location)

    if limit, do: {:ok, _} = Accounts.Daemons.set_max_concurrency(user_id, daemon.id, limit)
    %Daemon{id: daemon.id, location_id: location, token: pair.access_token}
  end

  @doc """
  Connects a daemon, reports a ready checkout of every enabled project and then
  its capabilities. Commands replayed on reconnect precede the last reply.
  """
  @spec online(%Daemon{}, map()) :: %Daemon{}
  def online(%Daemon{channel: nil} = peer, tools \\ %{"git" => true}) do
    {:ok, socket} = connect(UserSocket, %{"daemon_id" => peer.id, "access_token" => peer.token})
    {:ok, _, channel} = join(socket, "daemon:" <> peer.id)
    assert_reply push(channel, "project_locations", %{}), :ok, %{locations: locations}
    sequence = peer.sequence + 1

    for location <- locations do
      report = %{
        "project_id" => location.project_id,
        "generation" => location.generation,
        "sequence" => sequence,
        "ready" => true,
        "revision" => String.duplicate("a", 40)
      }

      assert_reply push(channel, "checkout_report", report), :ok
    end

    capabilities = %{"tools" => tools, "providers" => %{"openai" => true}}
    report = %{"os" => "linux", "capabilities" => capabilities}
    assert_reply push(channel, "report", report), :ok
    %{peer | channel: channel, sequence: sequence}
  end

  @doc "Reports the commits a daemon can read in a project's checkouts."
  @spec report_revisions(%Daemon{}, binary(), [String.t()], pos_integer()) :: %Daemon{}
  def report_revisions(%Daemon{} = peer, project_id, revisions, ttl \\ 90) do
    entries = for revision <- revisions, do: %{"project_id" => project_id, "revision" => revision}
    evidence = %{"version" => 1, "ttl_seconds" => ttl, "entries" => entries}

    assert_reply push(peer.channel, "heartbeat", %{"revisions" => evidence}), :ok, reply
    assert reply.revisions_version == 1
    peer
  end

  @doc "Creates an account client for a project without joining its channel."
  @spec observer(map(), binary()) :: %Observer{}
  def observer(user, project_id) do
    {:ok, token, _} = Auth.create_api_token(user)
    %Observer{token: token, topic: "project:" <> project_id}
  end

  @spec watch(%Observer{}) :: %Observer{}
  def watch(%Observer{channel: nil} = peer) do
    {:ok, socket} = connect(UserSocket, %{"token" => peer.token})
    {:ok, _, channel} = join(socket, peer.topic, %{"run_projection" => 2})
    %{peer | channel: channel}
  end

  @doc "Closes a peer's channel. Nothing is pushed to it after this returns."
  @spec disconnect(peer()) :: peer()
  def disconnect(%{channel: channel} = peer) do
    close_channel(channel.channel_pid)
    %{peer | channel: nil}
  end

  @doc "Closes every channel the calling process still has open."
  @spec disconnect_all() :: :ok
  def disconnect_all do
    {:links, links} = Process.info(self(), :links)

    for pid <- links,
        is_pid(pid),
        match?({:label, {Phoenix.Channel, _, _}}, Process.info(pid, :label)),
        do: close_channel(pid)

    :ok
  end

  defp close_channel(pid) do
    ref = Process.monitor(pid)
    Process.unlink(pid)
    Phoenix.Channel.Server.close(pid, 5_000)
    assert_receive {:DOWN, ^ref, :process, _, _}
  end

  @doc "Runs a GraphQL document over HTTP with the peer's own credential."
  @spec request(peer(), String.t(), map()) :: map()
  def request(peer, query, variables \\ %{}) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> peer.token)
    |> identify(peer)
    |> post("/graphql", %{query: query, variables: variables})
    |> json_response(200)
  end

  @spec request!(peer(), String.t(), map()) :: map()
  def request!(peer, query, variables \\ %{}) do
    response = request(peer, query, variables)
    refute response["errors"], inspect(response["errors"])
    response["data"]
  end

  @doc "Reports an execution's status as its daemon does."
  @spec report_execution(%Daemon{}, binary(), String.t(), String.t() | nil) :: map()
  def report_execution(%Daemon{} = peer, id, status, output \\ nil) do
    request!(
      peer,
      """
      mutation($id: Uuid4!, $status: String, $output: String) {
        updateStepExecution(id: $id, status: $status, output: $output) { id status }
      }
      """,
      %{id: id, status: status, output: output}
    )
  end

  defp identify(conn, %Daemon{id: id}), do: put_req_header(conn, "x-daemon-id", id)
  defp identify(conn, %Observer{}), do: conn
end
