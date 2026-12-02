# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.ResponseClassifier do
  @moduledoc """
  Normalizes application response classification at the persistence boundary.

  See [Response configuration](../../documentation/topics/strategies/idempotency.md#response-configuration).
  """

  alias AshOnetime.Error

  @callback classify(term(), map()) ::
              {:store, term()} | {:reject, term()} | {:rollback, term()}

  @spec classify(module(), term(), map()) ::
          {:store, term()} | {:reject, term()} | {:rollback, term()} | {:error, Error.t()}
  # rule:classifier-context-guard
  def classify(classifier, value, context) when is_atom(classifier) and is_map(context) do
    case classifier.classify(value, context) do
      # rule:classifier-outcome
      {outcome, classified} when outcome in [:store, :reject, :rollback] ->
        {outcome, classified}

      # rule:classifier-invalid
      _other ->
        {:error,
         Error.new(
           :response_classifier_invalid,
           "response classifier returned an invalid outcome"
         )}
    end
  rescue
    # rule:classifier-rescue
    _exception ->
      {:error, Error.new(:response_classifier_failed, "response classifier failed")}
  catch
    # rule:classifier-catch
    _kind, _reason ->
      {:error, Error.new(:response_classifier_failed, "response classifier failed")}
  end

  # rule:classifier-fallback
  def classify(_classifier, _value, _context) do
    {:error, Error.new(:response_classifier_invalid, "response classifier is invalid")}
  end
end
