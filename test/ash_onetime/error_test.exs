# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.ErrorTest do
  use ExUnit.Case, async: true

  alias AshOnetime.Error

  test "classifies errors and wrappers through the closed catalog" do
    error = Error.new(:lock_unavailable, "busy")
    assert Error.category(error) == :unavailable
    assert Error.category(%{errors: [error]}) == :unavailable
    assert Error.category(:maintenance_timeout) == :timeout
    assert Error.category(:outside_window) == :rejected
    assert Error.category(:unknown_code) == nil
    assert Error.category(%{}) == nil

    assert_raise ArgumentError, fn ->
      Error.new(:unknown_code, "invalid")
    end
  end

  describe "Splode integration (ARCH-1)" do
    @tag :error_splode_membership_mutation
    test "AshOnetime.Error is recognized as an Ash error" do
      error = Error.new(:nonce_already_used, "nonce was already used")

      assert Ash.Error.ash_error?(error) == true
    end

    test "the typed code survives Ash.Error.to_ash_error/1 (class :invalid)" do
      error = Error.new(:nonce_already_used, "nonce was already used")

      wrapped = Ash.Error.to_ash_error(error)

      assert wrapped.class == :invalid

      # The leaf carrying the code is either the wrapped result itself (single-error case)
      # or the single entry in .errors. Error.code/1 recovers it from either shape.
      assert Error.code(wrapped) == :nonce_already_used
    end

    test "a single error returned through the Ash pipeline keeps its code" do
      error =
        Error.new(:key_reused_with_different_request, "key was reused with a different request")

      wrapped = Ash.Error.to_ash_error(error)

      assert Error.code(wrapped) == :key_reused_with_different_request
    end

    test "multiple errors are wrapped in Ash.Error.Invalid and each code survives" do
      e1 = Error.new(:nonce_already_used, "nonce was already used")
      e2 = Error.new(:request_in_progress, "request is already processing")

      wrapped = Ash.Error.to_ash_error([e1, e2])

      # Multiple leaves collapse into the class wrapper.
      assert wrapped.class == :invalid
      assert %{errors: leaves} = wrapped
      codes = Enum.map(leaves, &Error.code/1)
      assert :nonce_already_used in codes
      assert :request_in_progress in codes

      assert Error.code(wrapped) in [:nonce_already_used, :request_in_progress]
    end
  end

  test "Ash preserves the class and package code of validation, refusal and fault leaves" do
    for {code, class} <- [
          invalid_token: :invalid,
          verification_failed: :forbidden,
          store_invariant: :framework,
          verification_timeout: :unknown
        ] do
      assert %Error{class: ^class} = error = Error.new(code, "fixed message")
      assert %Error{class: ^class} = Error.exception(code: code, message: "fixed message")
      assert %{class: ^class} = wrapped = Ash.Error.to_error_class(error)
      assert Error.code(wrapped) == code
    end
  end

  describe "Error.code/1 accessor" do
    test "returns the code from a leaf AshOnetime.Error" do
      error = Error.new(:request_in_progress, "request is already processing", %{claim_id: "abc"})
      assert Error.code(error) == :request_in_progress
    end

    test "returns the code from the wrapped class error" do
      error = Error.new(:nonce_already_used, "nonce was already used")
      wrapped = Ash.Error.to_ash_error(error)
      assert Error.code(wrapped) == :nonce_already_used
    end

    test "returns nil for a non-AshOnetime error" do
      assert Error.code(%ArgumentError{message: "nope"}) == nil
      assert Error.code(:not_even_an_exception) == nil
    end
  end

  describe "struct preservation" do
    test "user fields (code/message/details) are preserved verbatim" do
      details = %{claim_id: Ecto.UUID.generate(), strategy: :one_time_nonce}
      error = Error.new(:verification_timeout, "verification timed out", details)

      assert error.code == :verification_timeout
      assert error.message == "verification timed out"
      assert error.details == details
    end

    test "exception/1 defaults details to %{} (preserves the pre-Splode contract)" do
      # Splode's generated defexception gives user fields no defaults; without the
      # exception/1 override a direct raise/exception would yield details: nil, violating
      # the @type t :: details: map() contract. new/3 defaults it too.
      error = Error.exception(code: :nonce_already_used, message: "x")
      assert error.details == %{}

      error2 = Error.new(:nonce_already_used, "y")
      assert error2.details == %{}
    end

    test "pattern matching on %AshOnetime.Error{code: :x} still works" do
      error = Error.new(:duplicate_map_key, "duplicate")

      # The code-specific match sites (token.ex:224,227) must survive Splode membership.
      result =
        case error do
          %Error{code: :duplicate_map_key} -> :matched
          _other -> :missed
        end

      assert result == :matched
    end

    test "a framework error is still a Splode leaf" do
      error = Error.new(:store_invariant, "invariant violated")

      assert error.class == :framework
      assert Error.splode_error?() == true
      assert Error.error_class?() == false
    end
  end
end
