defmodule Sacrum.Repo.LocationExchangePropertyTest do
  @moduledoc """
  Compares generated `Daemons.exchange_bootstrap/3` histories with a pure model.

  Two accounts own two daemons each and share two location UUIDs, so histories
  mix malformed, foreign, repeated and valid IDs. Every command is checked for
  its result and for all enrollment rows, which exposes partial writes.
  Inputs are malformed by construction; the model never calls `Ecto.UUID`.
  """

  use Sacrum.DataCase, async: true
  use ExUnitProperties

  alias Sacrum.Repo.{Daemons, Users}
  alias Sacrum.Repo.Schemas.{ChatInstallation, Daemon, DaemonCredential}

  @daemons [{:a, 1}, {:a, 2}, {:b, 1}, {:b, 2}]

  setup do
    accounts =
      for account <- [:a, :b], into: %{} do
        suffix = System.unique_integer([:positive])

        {:ok, user} =
          Users.insert(%{
            email: "location-property-#{suffix}@example.com",
            username: "location_property#{suffix}",
            password: "password123"
          })

        {account, user.id}
      end

    %{accounts: accounts}
  end

  property "exchange results and durable state match the enrollment model", %{accounts: accounts} do
    check all(commands <- list_of(command(), min_length: 4, max_length: 16), max_runs: 200) do
      locations = {Ecto.UUID.generate(), Ecto.UUID.generate()}

      real =
        Map.new(@daemons, fn {account, _} = key ->
          {:ok, daemon, token} = Daemons.create(accounts[account])
          {key, %{id: daemon.id, token: token}}
        end)

      model = Map.new(@daemons, &{&1, %{location: nil, consumed?: false, exchanges: 0}})

      Enum.reduce(commands, {real, model}, fn command, {real, model} ->
        {real, model} = step(command, real, model, locations)
        assert_durable_state(real, model, accounts, locations)
        {real, model}
      end)
    end
  end

  defp command do
    frequency([
      {8, tuple({constant(:exchange), member_of(@daemons), location()})},
      {1, tuple({constant(:rotate), member_of(@daemons)})}
    ])
  end

  defp location do
    frequency([
      {1, constant(:omitted)},
      {4, tuple({constant(:malformed), malformed()})},
      {6, tuple({constant(:valid), member_of([0, 1]), member_of([:lower, :upper, :raw])})}
    ])
  end

  defp malformed do
    one_of([
      constant("bad"),
      constant(false),
      integer(),
      list_of(integer(), max_length: 3),
      filter(binary(max_length: 48), &(byte_size(&1) not in [16, 36])),
      # A canonical-length UUID with one hex digit or hyphen replaced.
      map(integer(0..35), fn position ->
        <<head::binary-size(^position), _, tail::binary>> =
          "0f8fad5b-d9cb-469f-a165-70867728950e"

        head <> "g" <> tail
      end)
    ])
  end

  defp step({:rotate, key}, real, model, _locations) do
    {:ok, %{token: token}} = Daemons.rotate_bootstrap(Repo.get!(Daemon, real[key].id))

    {put_in(real[key].token, token), put_in(model[key].consumed?, false)}
  end

  defp step({:exchange, key, input}, real, model, locations) do
    result =
      Daemons.exchange_bootstrap(real[key].id, real[key].token, options(input, locations))

    case predict(model, key, input) do
      {:ok, location} ->
        expected = location && elem(locations, location)
        assert {:ok, %{location_id: ^expected}, _pair} = result

        model =
          Map.update!(
            model,
            key,
            &%{location: location, consumed?: true, exchanges: &1.exchanges + 1}
          )

        {real, model}

      :rejected ->
        assert result == {:error, :invalid_credentials}
        {real, model}
    end
  end

  defp options(:omitted, _), do: []
  defp options({:malformed, value}, _), do: [location_id: value]

  defp options({:valid, index, form}, locations),
    do: [location_id: locations |> elem(index) |> spell(form)]

  defp spell(uuid, :lower), do: uuid
  defp spell(uuid, :upper), do: String.upcase(uuid)
  defp spell(uuid, :raw), do: uuid |> String.replace("-", "") |> Base.decode16!(case: :lower)

  defp predict(model, {account, _} = key, input) do
    %{location: bound, consumed?: consumed?} = model[key]

    case input do
      _ when consumed? -> :rejected
      :omitted -> {:ok, bound}
      {:malformed, _} -> :rejected
      {:valid, ^bound, _} -> {:ok, bound}
      {:valid, _, _} when bound != nil -> :rejected
      {:valid, index, _} -> if taken?(model, account, index), do: :rejected, else: {:ok, index}
    end
  end

  defp taken?(model, account, index),
    do:
      Enum.any?(model, fn {{owner, _}, daemon} -> {owner, daemon.location} == {account, index} end)

  defp assert_durable_state(real, model, accounts, locations) do
    ids = Enum.map(@daemons, &real[&1].id)

    daemons =
      from(d in Daemon, where: d.id in ^ids) |> Repo.all() |> Map.new(&{&1.id, &1})

    credentials =
      from(c in DaemonCredential, where: c.daemon_id in ^ids)
      |> Repo.all()
      |> Enum.group_by(& &1.daemon_id)

    for {key, expected} <- model do
      id = real[key].id
      issued = Enum.frequencies_by(credentials[id], & &1.credential_kind)
      consumed = Enum.count(credentials[id], & &1.consumed_at)

      assert daemons[id].location_id == (expected.location && elem(locations, expected.location))
      assert is_nil(daemons[id].enrolled_at) == (expected.exchanges == 0)
      assert consumed == expected.exchanges
      assert Map.get(issued, "access", 0) == expected.exchanges
      assert Map.get(issued, "refresh", 0) == expected.exchanges
    end

    bound =
      for {{account, _}, %{location: index}} when index != nil <- model,
          do: {accounts[account], elem(locations, index)}

    installations =
      Repo.all(
        from i in ChatInstallation,
          where: i.id in ^Tuple.to_list(locations),
          select: {i.user_id, i.location_id}
      )

    assert Enum.sort(installations) == Enum.sort(bound)
  end
end
