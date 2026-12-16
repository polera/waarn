defmodule Waarn.Classifier.Questions do
  def build(route) do
    route_question = %{
      "type" => "choice",
      "instructions" => route.instructions || "Select the best model tier for this request",
      "criteria" => route.criteria || %{}
    }

    noul_questions =
      route
      |> Map.get(:guardrail_nouls, %{})
      |> Map.new(fn {name, spec} ->
        {to_string(name),
         %{
           "type" => "noul",
           "instructions" => spec.instructions || to_string(name)
         }}
      end)

    Map.put(noul_questions, "route", route_question)
  end
end
