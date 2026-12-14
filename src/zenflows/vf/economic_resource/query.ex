# SPDX-License-Identifier: AGPL-3.0-or-later
# Zenflows is software that implements the Valueflows vocabulary.
# Zenflows is designed, written, and maintained by srfsh <srfsh@dyne.org>
# Copyright (C) 2021-2023 Dyne.org foundation <foundation@dyne.org>.
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU Affero General Public License as
# published by the Free Software Foundation, either version 3 of the
# License, or (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU Affero General Public License for more details.
#
# You should have received a copy of the GNU Affero General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.

defmodule Zenflows.VF.EconomicResource.Query do
@moduledoc false

import Ecto.Query

alias Ecto.{Changeset, Queryable}
alias Zenflows.DB.{ID, Page, Repo, Schema, Validate}
alias Zenflows.VF.{EconomicEvent, EconomicResource, SpatialThing}

@spec all(Page.t()) :: {:ok, Queryable.t()} | {:error, Changeset.t()}
def all(%{filter: nil, order_by: nil}), do: {:ok, EconomicResource}
def all(%{filter: nil, order_by: order_by}) do
	{:ok, apply_order_by(EconomicResource, order_by)}
end
def all(%{filter: nil}), do: {:ok, EconomicResource}
def all(%{filter: params} = page) do
	with {:ok, filters} <- all_validate(params) do
		q =
			EconomicResource
			|> apply_filters(filters)
			|> apply_order_by(Map.get(page, :order_by))
		{:ok, q}
	end
end

# Applies a validated filter list to `base`.
#
# The `or_*` filters form a single OR group that is ANDed with everything
# else -- e.g. `conforms_to: [...] AND (name ILIKE ... OR note ILIKE ...)`.
# They must NOT be added with Ecto's `or_where/3`: that appends a
# top-level `OR` with lower precedence than the `AND`-joined `where`
# clauses, so `(a AND b) OR c` -- letting a single `or_name` return every
# row in the table regardless of the other filters.  Instead the `or_*`
# filters are folded into one `dynamic/2` expression and applied with a
# single `where/3`.
@spec apply_filters(Queryable.t(), keyword()) :: Queryable.t()
defp apply_filters(base, filters) do
	{geo_filters, rest} = Enum.split_with(filters, fn {k, _} ->
		k in [:near_lat, :near_long, :near_distance_km]
	end)
	{or_filters, and_filters} = Enum.split_with(rest, fn {k, _} -> or_key?(k) end)

	and_filters
	|> Enum.reduce(base, &all_f(&2, &1))
	|> apply_or_filters(or_filters)
	|> apply_geo_filter(Map.new(geo_filters))
end

@spec or_key?(atom()) :: boolean()
defp or_key?(k), do: match?("or_" <> _, Atom.to_string(k))

@spec apply_or_filters(Queryable.t(), keyword()) :: Queryable.t()
defp apply_or_filters(q, []), do: q
defp apply_or_filters(q, [first | rest]) do
	combined =
		Enum.reduce(rest, or_f(first), fn f, acc ->
			dynamic(^acc or ^or_f(f))
		end)
	where(q, ^combined)
end

@spec all_f(Queryable.t(), {atom(), term()}) :: Queryable.t()
defp all_f(q, {:id, v}),
	do: where(q, [x], x.id in ^v)
defp all_f(q, {:not_id, v}),
	do: where(q, [x], x.id not in ^v)
defp all_f(q, {:classified_as, v}),
	do: where(q, [x], fragment("? @> ?", x.classified_as, ^v))
defp all_f(q, {:primary_accountable, v}),
	do: where(q, [x], x.primary_accountable_id in ^v)
defp all_f(q, {:not_primary_accountable, v}),
	do: where(q, [x], x.primary_accountable_id not in ^v)
defp all_f(q, {:custodian, v}),
	do: where(q, [x], x.custodian_id in ^v)
defp all_f(q, {:not_custodian, v}),
	do: where(q, [x], x.custodian_id not in ^v)
defp all_f(q, {:conforms_to, v}),
	do: where(q, [x], x.conforms_to_id in ^v)
defp all_f(q, {:gt_onhand_quantity_has_numerical_value, v}),
	do: where(q, [x], x.onhand_quantity_has_numerical_value > ^v)
defp all_f(q, {:name, v}),
	do: where(q, [x], ilike(x.name, ^"%#{v}%"))
defp all_f(q, {:note, v}),
	do: where(q, [x], ilike(x.note, ^"%#{v}%"))
defp all_f(q, {:repo, v}),
	do: where(q, [x], x.repo == ^v)

# One `or_*` filter as a `dynamic/2` boolean expression; combined by
# `apply_or_filters/2` into a single ORed `where`.
defp or_f({:or_id, v}),
	do: dynamic([x], x.id in ^v)
defp or_f({:or_classified_as, v}),
	do: dynamic([x], fragment("? @> ?", x.classified_as, ^v))
defp or_f({:or_primary_accountable, v}),
	do: dynamic([x], x.primary_accountable_id in ^v)
defp or_f({:or_custodian, v}),
	do: dynamic([x], x.custodian_id in ^v)
defp or_f({:or_conforms_to, v}),
	do: dynamic([x], x.conforms_to_id in ^v)
defp or_f({:or_gt_onhand_quantity_has_numerical_value, v}),
	do: dynamic([x], x.onhand_quantity_has_numerical_value > ^v)
defp or_f({:or_name, v}),
	do: dynamic([x], ilike(x.name, ^"%#{v}%"))
defp or_f({:or_note, v}),
	do: dynamic([x], ilike(x.note, ^"%#{v}%"))
defp or_f({:or_repo, v}),
	do: dynamic([x], x.repo == ^v)

@spec apply_geo_filter(Queryable.t(), map()) :: Queryable.t()
defp apply_geo_filter(q, %{near_lat: lat, near_long: long, near_distance_km: dist}) do
	lat = Decimal.to_float(lat)
	long = Decimal.to_float(long)
	dist = Decimal.to_float(dist)

	from x in q,
		join: loc in SpatialThing,
		on: loc.id == x.current_location_id,
		where: not is_nil(loc.lat) and not is_nil(loc.long),
		where: fragment(
			"(6371 * acos(LEAST(1.0, cos(radians(?)) * cos(radians(?::float8)) * cos(radians(?::float8) - radians(?)) + sin(radians(?)) * sin(radians(?::float8))))) <= ?",
			^lat, loc.lat, loc.long, ^long, ^lat, loc.lat, ^dist
		)
end
defp apply_geo_filter(q, _), do: q

@spec apply_order_by(Queryable.t(), map() | nil) :: Queryable.t()
defp apply_order_by(q, nil), do: q
defp apply_order_by(q, %{field: :created_at, direction: :asc}),
	do: order_by(q, [x], asc: x.id)
defp apply_order_by(q, %{field: :created_at, direction: :desc}),
	do: order_by(q, [x], desc: x.id)
defp apply_order_by(q, %{field: :name, direction: :asc}),
	do: order_by(q, [x], asc: x.name)
defp apply_order_by(q, %{field: :name, direction: :desc}),
	do: order_by(q, [x], desc: x.name)

@doc "Builds a filtered query from filter params (without pagination)."
@spec filtered_query(nil | map()) :: {:ok, Queryable.t()} | {:error, Changeset.t()}
def filtered_query(nil), do: {:ok, EconomicResource}
def filtered_query(params) do
	with {:ok, filters} <- all_validate(params) do
		{:ok, apply_filters(EconomicResource, filters)}
	end
end

@doc "Counts distinct primary_accountable_id values for the given filter params."
@spec count_distinct_primary_accountable(nil | map())
	:: {:ok, non_neg_integer()} | {:error, Changeset.t()}
def count_distinct_primary_accountable(filter_params) do
	with {:ok, q} <- filtered_query(filter_params) do
		count =
			from(x in q, select: count(x.primary_accountable_id, :distinct))
			|> Repo.one()
		{:ok, count}
	end
end

@doc """
Counts all economic resources matching the given filter params,
ignoring pagination.  This is the true total, as opposed to
`Zenflows.GQL.Connection`'s `total_count`, which only reflects
the number of records fetched for the current page.
"""
@spec count(nil | map())
	:: {:ok, non_neg_integer()} | {:error, Changeset.t()}
def count(filter_params) do
	with {:ok, q} <- filtered_query(filter_params) do
		count =
			from(x in q, select: count(x.id))
			|> Repo.one()
		{:ok, count}
	end
end

@spec all_validate(Schema.params())
	:: {:ok, Changeset.data()} | {:error, Changeset.t()}
defp all_validate(params) do
	{%{}, %{
		id: {:array, ID},
		or_id: {:array, ID},
		not_id: {:array, ID},
		classified_as: {:array, :string},
		or_classified_as: {:array, :string},
		primary_accountable: {:array, ID},
		or_primary_accountable: {:array, ID},
		not_primary_accountable: {:array, ID},
		custodian: {:array, ID},
		or_custodian: {:array, ID},
		not_custodian: {:array, ID},
		conforms_to: {:array, ID},
		or_conforms_to: {:array, ID},
		gt_onhand_quantity_has_numerical_value: :decimal,
		or_gt_onhand_quantity_has_numerical_value: :decimal,
		name: :string,
		or_name: :string,
		note: :string,
		or_note: :string,
		repo: :string,
		or_repo: :string,
		near_lat: :decimal,
		near_long: :decimal,
		near_distance_km: :decimal,
	}}
	|> Changeset.cast(params, ~w[
		id or_id not_id
		classified_as or_classified_as
		primary_accountable or_primary_accountable not_primary_accountable
		custodian or_custodian not_custodian
		conforms_to or_conforms_to
		gt_onhand_quantity_has_numerical_value
		or_gt_onhand_quantity_has_numerical_value
		name or_name note or_note repo or_repo
		near_lat near_long near_distance_km
	]a)
	|> Validate.class(:id)
	|> Validate.class(:or_id)
	|> Validate.class(:not_id)
	|> Validate.exist_nand([:id, :or_id])
	|> Validate.class(:classified_as)
	|> Validate.class(:or_classified_as)
	|> Validate.exist_nand([:classified_as, :or_classified_as])
	|> Validate.class(:primary_accountable)
	|> Validate.class(:or_primary_accountable)
	|> Validate.class(:not_primary_accountable)
	|> Validate.exist_nand([:primary_accountable, :or_primary_accountable])
	|> Validate.class(:custodian)
	|> Validate.class(:or_custodian)
	|> Validate.class(:not_custodian)
	|> Validate.exist_nand([:custodian, :or_custodian])
	|> Validate.class(:conforms_to)
	|> Validate.class(:or_conforms_to)
	|> Validate.exist_nand([:conforms_to, :or_conforms_to])
	|> Changeset.validate_number(:gt_onhand_quantity_has_numerical_value,
		greater_than_or_equal_to: 0)
	|> Changeset.validate_number(:or_gt_onhand_quantity_has_numerical_value,
		greater_than_or_equal_to: 0)
	|> Validate.exist_nand([
		:gt_onhand_quantity_has_numerical_value,
		:or_gt_onhand_quantity_has_numerical_value,
	])
	|> Validate.name(:name)
	|> Validate.name(:or_name)
	|> Validate.note(:note)
	|> Validate.note(:or_note)
	|> Validate.exist_nand([:name, :or_name])
	|> Validate.exist_nand([:note, :or_note])
	|> Validate.exist_nand([:repo, :or_repo])
	|> Validate.escape_like(:name)
	|> Validate.escape_like(:or_name)
	|> Validate.escape_like(:note)
	|> Validate.escape_like(:or_note)
	|> validate_geo_params()
	|> Changeset.apply_action(nil)
end

@spec validate_geo_params(Changeset.t()) :: Changeset.t()
defp validate_geo_params(cset) do
	near_lat = Changeset.get_change(cset, :near_lat)
	near_long = Changeset.get_change(cset, :near_long)
	near_dist = Changeset.get_change(cset, :near_distance_km)

	geo_fields = [near_lat, near_long, near_dist]
	provided = Enum.count(geo_fields, & &1 != nil)

	cond do
		provided == 0 ->
			cset
		provided != 3 ->
			cset
			|> maybe_geo_error(:near_lat, near_lat, "near_lat, near_long, and near_distance_km must all be provided together")
			|> maybe_geo_error(:near_long, near_long, "near_lat, near_long, and near_distance_km must all be provided together")
			|> maybe_geo_error(:near_distance_km, near_dist, "near_lat, near_long, and near_distance_km must all be provided together")
		true ->
			cset
			|> Changeset.validate_number(:near_lat,
				greater_than_or_equal_to: -90, less_than_or_equal_to: 90)
			|> Changeset.validate_number(:near_long,
				greater_than_or_equal_to: -180, less_than_or_equal_to: 180)
			|> Changeset.validate_number(:near_distance_km,
				greater_than: 0)
	end
end

defp maybe_geo_error(cset, field, nil, msg),
	do: Changeset.add_error(cset, field, msg)
defp maybe_geo_error(cset, _field, _val, _msg), do: cset

@spec previous(Schema.id()) :: Queryable.t()
def previous(id) do
	from e in EconomicEvent,
		or_where: not is_nil(e.output_of_id) and e.resource_inventoried_as_id == ^id,
		or_where: e.to_resource_inventoried_as_id == ^id,
		or_where: e.action_id in ["raise", "lower"] and e.resource_inventoried_as_id == ^id
end

@spec classifications(Page.t()) :: {:ok, Queryable.t()} | {:error, Changeset.t()}
def classifications(%{filter: nil}) do
	{:ok, from(r in EconomicResource,
		select: fragment("distinct unnest(?)", r.classified_as))}
end
def classifications(%{filter: params}) do
	with {:ok, filters} <- classifications_validate(params) do
		{:ok, Enum.reduce(filters,
			subquery(from(r in EconomicResource,
				select: %{classified_as: fragment("distinct unnest(?)", r.classified_as)})),
			&classifications_f(&2, &1))
			|> select([x], x.classified_as)}
	end
end

@spec classifications_validate(Schema.params())
	:: {:ok, Changeset.data()} | {:error, Changeset.t()}
defp classifications_validate(params) do
	{%{}, %{uri: :string, or_uri: :string, not_urls: :string}}
	|> Changeset.cast(params, [:uri])
	|> Validate.exist_nand([:uri, :or_uri])
	|> Validate.escape_like(:uri)
	|> Validate.escape_like(:or_uri)
	|> Validate.escape_like(:not_uri)
	|> Changeset.apply_action(nil)
end

defp classifications_f(q, {:uri, v}),
	do: where(q, [x], ilike(x.classified_as, ^"%#{v}%"))
defp classifications_f(q, {:or_uri, v}),
	do: or_where(q, [x], ilike(x.classified_as, ^"%#{v}%"))
defp classifications_f(q, {:not_uri, v}),
	do: where(q, [x], not ilike(x.classified_as, ^"%#{v}%"))
end
