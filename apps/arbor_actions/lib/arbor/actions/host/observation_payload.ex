defmodule Arbor.Actions.Host.ObservationPayload do
  @moduledoc false
  @behaviour Arbor.Contracts.ActionRuntime.ObservationPayload
  alias Arbor.Actions.Comms.PublishConversationNotice

  def project(:started, PublishConversationNotice = module, _value, _ordinary),
    do: {:ok, %{action: module.name(), params: %{private: true}}}

  def project(:completed, PublishConversationNotice = module, _value, _ordinary),
    do: {:ok, %{action: module.name(), result: %{private: true}}}

  def project(:failed, PublishConversationNotice = module, _value, _ordinary),
    do: {:ok, %{action: module.name(), error: :notice_publication_refused}}

  def project(_type, _module, _value, ordinary) when is_function(ordinary, 0),
    do: {:ok, ordinary.()}
end
