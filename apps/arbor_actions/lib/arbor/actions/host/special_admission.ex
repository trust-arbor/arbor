defmodule Arbor.Actions.Host.SpecialAdmission do
  @moduledoc false
  @behaviour Arbor.Contracts.ActionRuntime.SpecialAdmission
  alias Arbor.Actions.Comms.PublishConversationNotice
  def classify(PublishConversationNotice), do: :special
  def classify(_module), do: :ordinary

  def execute(PublishConversationNotice, principal, params, context, run),
    do: Arbor.Actions.NativeConversationNotice.execute(principal, params, context, run)
end
