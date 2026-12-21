defmodule WaarnWeb.Schemas do
  alias OpenApiSpex.Schema

  defmodule ChatMessage do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ChatMessage",
      type: :object,
      properties: %{
        role: %Schema{type: :string, enum: ["system", "developer", "user", "assistant", "tool"]},
        content: %Schema{nullable: true},
        name: %Schema{type: :string},
        tool_call_id: %Schema{type: :string},
        tool_calls: %Schema{type: :array, items: %Schema{type: :object}}
      },
      required: [:role]
    })
  end

  defmodule ChatCompletionRequest do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ChatCompletionRequest",
      type: :object,
      properties: %{
        model: %Schema{type: :string},
        messages: %Schema{type: :array, items: ChatMessage},
        stream: %Schema{type: :boolean, default: false},
        temperature: %Schema{type: :number},
        top_p: %Schema{type: :number},
        max_tokens: %Schema{type: :integer},
        stop: %Schema{},
        tools: %Schema{type: :array, items: %Schema{type: :object}},
        tool_choice: %Schema{},
        response_format: %Schema{type: :object},
        reasoning_effort: %Schema{type: :string},
        reasoning: %Schema{type: :object}
      },
      required: [:model, :messages]
    })
  end

  defmodule Usage do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "Usage",
      type: :object,
      properties: %{
        prompt_tokens: %Schema{type: :integer},
        completion_tokens: %Schema{type: :integer},
        total_tokens: %Schema{type: :integer}
      }
    })
  end

  defmodule ChatCompletionResponse do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ChatCompletionResponse",
      type: :object,
      properties: %{
        id: %Schema{type: :string},
        object: %Schema{type: :string},
        created: %Schema{type: :integer},
        model: %Schema{type: :string},
        choices: %Schema{type: :array, items: %Schema{type: :object}},
        usage: Usage
      }
    })
  end

  defmodule EmbeddingRequest do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EmbeddingRequest",
      type: :object,
      properties: %{
        model: %Schema{type: :string},
        input: %Schema{}
      },
      required: [:model, :input]
    })
  end

  defmodule EmbeddingResponse do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EmbeddingResponse",
      type: :object,
      properties: %{
        object: %Schema{type: :string},
        model: %Schema{type: :string},
        data: %Schema{type: :array, items: %Schema{type: :object}},
        usage: Usage
      }
    })
  end

  defmodule ModelListResponse do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ModelListResponse",
      type: :object,
      properties: %{
        object: %Schema{type: :string},
        data: %Schema{type: :array, items: %Schema{type: :object}}
      }
    })
  end

  defmodule ModelInfoResponse do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ModelInfoResponse",
      type: :object,
      properties: %{
        data: %Schema{type: :array, items: %Schema{type: :object}}
      }
    })
  end

  defmodule HealthResponse do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "HealthResponse",
      type: :object,
      properties: %{
        status: %Schema{type: :string}
      }
    })
  end

  defmodule ResponsesRequest do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ResponsesRequest",
      type: :object,
      properties: %{
        model: %Schema{type: :string},
        input: %Schema{},
        instructions: %Schema{type: :string},
        max_output_tokens: %Schema{type: :integer},
        temperature: %Schema{type: :number},
        tools: %Schema{type: :array, items: %Schema{type: :object}},
        reasoning_effort: %Schema{type: :string},
        reasoning: %Schema{type: :object}
      },
      required: [:model, :input]
    })
  end

  defmodule ResponsesResponse do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ResponsesResponse",
      type: :object,
      properties: %{
        id: %Schema{type: :string},
        object: %Schema{type: :string},
        status: %Schema{type: :string},
        model: %Schema{type: :string},
        output: %Schema{type: :array, items: %Schema{type: :object}},
        output_text: %Schema{type: :string}
      }
    })
  end

  defmodule AnthropicMessageRequest do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AnthropicMessageRequest",
      type: :object,
      properties: %{
        model: %Schema{type: :string},
        max_tokens: %Schema{type: :integer},
        system: %Schema{type: :string},
        messages: %Schema{type: :array, items: %Schema{type: :object}},
        tools: %Schema{type: :array, items: %Schema{type: :object}}
      },
      required: [:model, :messages]
    })
  end

  defmodule AnthropicMessageResponse do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AnthropicMessageResponse",
      type: :object,
      properties: %{
        id: %Schema{type: :string},
        type: %Schema{type: :string},
        role: %Schema{type: :string},
        model: %Schema{type: :string},
        content: %Schema{type: :array, items: %Schema{type: :object}},
        stop_reason: %Schema{type: :string}
      }
    })
  end

  defmodule ImageGenerationRequest do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ImageGenerationRequest",
      type: :object,
      properties: %{
        model: %Schema{type: :string},
        prompt: %Schema{type: :string},
        n: %Schema{type: :integer, default: 1},
        size: %Schema{type: :string}
      },
      required: [:model, :prompt]
    })
  end

  defmodule AudioSpeechRequest do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AudioSpeechRequest",
      type: :object,
      properties: %{
        model: %Schema{type: :string},
        input: %Schema{type: :string},
        voice: %Schema{type: :string}
      },
      required: [:model, :input]
    })
  end

  defmodule RerankRequest do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RerankRequest",
      type: :object,
      properties: %{
        model: %Schema{type: :string},
        query: %Schema{type: :string},
        documents: %Schema{type: :array, items: %Schema{type: :string}},
        top_n: %Schema{type: :integer}
      },
      required: [:model, :query, :documents]
    })
  end

  defmodule ErrorResponse do
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ErrorResponse",
      type: :object,
      properties: %{
        error: %Schema{
          type: :object,
          properties: %{
            message: %Schema{type: :string},
            type: %Schema{type: :string}
          }
        }
      }
    })
  end
end
