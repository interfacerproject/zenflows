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

defmodule Zenflows.Authz.ResourceControl.Domain do
@moduledoc "Reads of resource control, and its creation with each new resource."

import Ecto.Query, only: [from: 2]

alias Ecto.Multi
alias Zenflows.Authz
alias Zenflows.Authz.{ExecutionContext, Facts, Log, ResourceControl}
alias Zenflows.DB.Repo
alias Zenflows.VF.{EconomicResource, Person}

@spec one(Ecto.Repo.t(), String.t()) :: {:ok, ResourceControl.t()} | {:error, String.t()}
def one(repo \\ Repo, resource_id) do
	case repo.get_by(ResourceControl, resource_id: resource_id) do
		nil -> {:error, "not found"}
		found -> {:ok, found}
	end
end

@doc """
Insert the control row (and its log entry) for the resource stored
under `res_key`.  Migration contexts are skipped: the backfill
migration covers resources created by earlier migrations.

An `:anonymous` principal must first clear `resource.create` through
`Zenflows.Authz.authorize/3`; a deny aborts the multi (so the event
and resource are rolled back too), rather than falling back to
assigning control to the declared receiver.

`controller:` overrides the controller (transfer-type events give the
new resource to the receiver); `event_id:` is recorded in the log
entry.
"""
@spec multi_on_create(Multi.t(), ExecutionContext.t(), term(), Keyword.t()) :: Multi.t()
def multi_on_create(m, ctx, res_key, opts \\ [])
def multi_on_create(m, %ExecutionContext{principal: {:service, :migration, _}}, _res_key, _opts), do: m
def multi_on_create(m, ctx, res_key, opts) do
	m
	|> Multi.run("#{res_key}.control", fn repo, changes ->
		%EconomicResource{} = res = Map.fetch!(changes, res_key)
		with :ok <- check_anonymous(ctx) do
			{controller_id, source} =
				case Keyword.get(opts, :controller) do
					nil -> controller_for(repo, ctx, res)
					cid -> {cid, :creation}
				end
			%{resource_id: res.id, controller_id: controller_id, source: source}
			|> ResourceControl.changeset()
			|> repo.insert()
		end
	end)
	|> Log.multi_insert("#{res_key}.control.log", ctx, fn changes ->
		control = Map.fetch!(changes, "#{res_key}.control")
		res = Map.fetch!(changes, res_key)
		%{
			action: "resource_control.set",
			target_type: "economic_resource",
			target_id: control.resource_id,
			subject_id: control.controller_id,
			after:
				%{
					controller_id: control.controller_id,
					source: control.source,
					declared_receiver_id: res.primary_accountable_id,
				}
				|> put_present(:event_id, Keyword.get(opts, :event_id)),
		}
	end)
end

@doc """
Contained resources follow their container (#984).  A transfer-type
event that hands a container to its receiver gives the receiver control
of what the container holds too, in the same transaction, one log entry
per row that changes.  Rows the receiver already controls are left as
they are.  Called after the contained resources were re-pointed to the
new container (`evt.to_resource_inventoried_as_id`); their rows are
already locked FOR UPDATE by `EventFacts.load/3`.
"""
@spec multi_follow_container(Multi.t(), ExecutionContext.t(), term(), map()) :: Multi.t()
def multi_follow_container(m, %ExecutionContext{principal: {:service, :migration, _}}, _key, _evt), do: m
def multi_follow_container(m, ctx, key, evt) do
	Multi.run(m, key, fn repo, _ ->
		%{to_resource_inventoried_as_id: container_id, receiver_id: receiver_id, id: event_id} = evt
		from(c in ResourceControl,
			join: r in EconomicResource, on: r.id == c.resource_id,
			where: r.contained_in_id == ^container_id and c.controller_id != ^receiver_id,
			order_by: c.resource_id,
			lock: "FOR UPDATE")
		|> repo.all()
		|> Enum.reduce_while({:ok, []}, fn c, {:ok, acc} ->
			with {:ok, moved} <-
					c
					|> ResourceControl.changeset(%{controller_id: receiver_id, source: :transfer, epoch: c.epoch + 1})
					|> repo.update(),
					{:ok, _} <- Log.insert(repo, ctx, %{
						action: "resource_control.set",
						target_type: "economic_resource",
						target_id: c.resource_id,
						subject_id: receiver_id,
						before: %{controller_id: c.controller_id, source: c.source, epoch: c.epoch},
						after: %{controller_id: receiver_id, source: :transfer, epoch: moved.epoch,
							event_id: event_id, container_id: container_id},
					}) do
				{:cont, {:ok, [moved | acc]}}
			else
				{:error, _} = err -> {:halt, err}
			end
		end)
	end)
end

defp put_present(map, _key, nil), do: map
defp put_present(map, key, value), do: Map.put(map, key, value)

# Anonymous callers must clear `resource.create` before we'll record
# control; everyone else (verified Person, services) is handled by
# `controller_for/3` directly.
@spec check_anonymous(ExecutionContext.t()) :: :ok | {:error, :forbidden | :unauthenticated}
defp check_anonymous(%ExecutionContext{principal: :anonymous} = ctx),
	do: Authz.authorize(ctx, "resource.create", %Facts{})
defp check_anonymous(_ctx), do: :ok

@doc """
Who controls a new resource.  For `raise`/`produce` (and any other
non-transfer creation): the verified creator, or the receiving
organization when the creator is its admin.

For transfer-type creations (`transfer`, `transferAllRights`,
`transferCustody`, `move`), the caller passes `controller:` in
`multi_on_create/4`, overriding this function with the event's
receiver — the declared receiver *is* the controller there, decided
by `EventPolicy` before the resource is created.

The primary-accountable fallback (the final clause below) is reached
only for an `:anonymous` principal, and only once that principal has
cleared `resource.create` in `multi_on_create/4` — which in practice
means `allow_unchecked: true` (dev/test only; refused in production).
"""
@spec controller_for(Ecto.Repo.t(), ExecutionContext.t(), EconomicResource.t())
	:: {String.t(), ResourceControl.source()}
def controller_for(repo, %ExecutionContext{principal: %Person{id: pid}} = ctx, res) do
	receiver = res.primary_accountable_id
	cond do
		receiver == pid -> {pid, :creation}
		MapSet.member?(Facts.admin_of(repo, ctx, [receiver]), receiver) -> {receiver, :creation}
		true -> {pid, :creation}
	end
end
def controller_for(_repo, %ExecutionContext{principal: {:service, :import, _}}, res),
	do: {res.primary_accountable_id, :admin}
def controller_for(_repo, _ctx, res),
	do: {res.primary_accountable_id, :creation}

@doc "Control for an imported resource; idempotent, logged on first insert."
@spec ensure_for_import(Ecto.Repo.t(), ExecutionContext.t(), EconomicResource.t())
	:: {:ok, ResourceControl.t()} | {:error, term()}
def ensure_for_import(repo, ctx, %EconomicResource{} = res) do
	case one(repo, res.id) do
		{:ok, control} -> {:ok, control}
		{:error, _} ->
			{controller_id, source} = controller_for(repo, ctx, res)
			with {:ok, control} <-
					%{resource_id: res.id, controller_id: controller_id, source: source}
					|> ResourceControl.changeset()
					|> repo.insert(),
				{:ok, _} <- Log.insert(repo, ctx, %{
					action: "resource_control.set",
					target_type: "economic_resource",
					target_id: res.id,
					subject_id: controller_id,
					after: %{controller_id: controller_id, source: source},
				}) do
				{:ok, control}
			end
	end
end
end
