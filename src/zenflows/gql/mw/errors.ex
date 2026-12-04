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

defmodule Zenflows.GQL.MW.Errors do
@moduledoc """
Absinthe middleware for changesets and safe structured domain errors.
"""

alias Ecto.Changeset, as: Chgset

@behaviour Absinthe.Middleware

@impl true
def call(res, _) do
	%{res | errors: Enum.flat_map(res.errors, &handle/1)}
end

defp handle(%Chgset{} = cset) do
	cset
	|> Chgset.traverse_errors(&elem(&1, 0))
	|> Enum.map(fn {k, v} -> "#{k}: #{inspect(v)}" end)
end

defp handle(:forbidden),
	do: [%{message: "forbidden", extensions: %{code: "FORBIDDEN"}}]

defp handle(:unauthenticated),
	do: [%{message: "unauthenticated", extensions: %{code: "UNAUTHENTICATED"}}]

defp handle(:conflict),
	do: [%{message: "metadata changed", extensions: %{code: "CONFLICT"}}]

defp handle({:bad_user_input, message}) when is_binary(message),
	do: [%{message: message, extensions: %{code: "BAD_USER_INPUT"}}]

# `reason` tells clients which conflict it is, so they can explain it
# instead of a generic "this changed" message.
defp handle(:proposal_not_pending),
	do: [%{message: "proposal is not pending", extensions: %{code: "CONFLICT", reason: "proposal_not_pending"}}]

defp handle(:origin_not_on_hand),
	do: [%{message: "the resource has no units on hand to take the contribution",
		extensions: %{code: "CONFLICT", reason: "origin_not_on_hand"}}]

defp handle(:not_contribution_proposal),
	do: [%{message: "not a contribution proposal", extensions: %{code: "BAD_USER_INPUT"}}]

defp handle(:invalid_metadata_patch),
	do: [%{message: "invalid metadata patch", extensions: %{code: "BAD_USER_INPUT"}}]

defp handle(error) do
	[error]
end
end
