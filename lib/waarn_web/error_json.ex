defmodule WaarnWeb.ErrorJSON do
  def render(template, _assigns) do
    %{
      error: %{
        message: Phoenix.Controller.status_message_from_template(template),
        type: "gateway_error"
      }
    }
  end
end
