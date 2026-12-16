defmodule Recollect.Embedding.FailingMock do
  @moduledoc false
  # Simulates an embedding provider outage (e.g. HTTP 402 insufficient credits).
  @behaviour Recollect.EmbeddingProvider

  @impl true
  def dimensions(_opts), do: 1536

  @impl true
  def generate(_texts, _opts), do: {:error, "HTTP 402: Insufficient credits"}

  @impl true
  def embed(_text, _opts), do: {:error, "HTTP 402: Insufficient credits"}

  @impl true
  def model_id(_opts), do: "failing-mock"
end
