defmodule Arbor.Actions.Host.SpecialAdmission do
  alias Arbor.Actions.NativeConversationNotice, as: ActionsNativeConversationNotice

  @moduledoc false
  @behaviour Arbor.Contracts.ActionRuntime.SpecialAdmission
  alias Arbor.Actions.Comms.PublishConversationNotice
  def classify(PublishConversationNotice), do: :special
  def classify(_module), do: :ordinary

  def execute(PublishConversationNotice, principal, params, context, run),
    do: ActionsNativeConversationNotice.execute(principal, params, context, run)
end
