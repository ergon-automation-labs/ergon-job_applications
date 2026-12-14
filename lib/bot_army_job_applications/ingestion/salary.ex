defmodule BotArmyJobApplications.Ingestion.Salary do
  @moduledoc """
  Reads a posted pay range out of a job description, or out of an Ashby payload.

  2,521 board listings landed with `salary_range: nil` because nothing ever
  filled it. Greenhouse's board API has no structured pay field (verified
  2026-12-13 against cloudflare, datadog and anthropic: no `pay_input_ranges`),
  but the range is usually in the description — 215 of Datadog's 405 open roles
  state one — so the only way to see comp from Greenhouse is to read the text.
  Ashby publishes it structured, which `from_compensation/1` reads instead of
  guessing.

  Answers `%{"min" => integer, "max" => integer, "currency" => currency,
  "interval" => "year" | "hour"}`, or `nil`. A range this module cannot read is
  `nil` — not measured — never `0`, so a shortlist can say "no comp posted"
  rather than claiming a floor of zero.
  """

  # A "range" under thirty thousand a year is a daily rate, a signing bonus or a
  # typo. Guessing it into the annual column is worse than leaving it unread.
  @annual_floor 30_000
  @annual_ceiling 2_000_000
  @hourly_floor 15
  @hourly_ceiling 1_000

  @range ~r/[$£€]\s*(\d[\d,\.]*)\s*([kK])?\s*(?:-|–|—|to|through)\s*[$£€]?\s*(\d[\d,\.]*)\s*([kK])?/u

  @hourly_marker ~r{/\s*(?:hr|hour)\b|\bper\s+hour\b|hourly}i

  @doc "A pay range read from description text, or `nil`."
  @spec extract(String.t() | nil) :: map() | nil
  def extract(nil), do: nil

  def extract(text) when is_binary(text) do
    plain = text |> decode_entities() |> strip_tags() |> collapse()
    interval = if Regex.match?(@hourly_marker, plain), do: "hour", else: "year"

    @range
    |> Regex.scan(plain)
    |> Enum.find_value(fn [_all | groups] ->
      # `Regex.scan` drops trailing empty capture groups, so a range written
      # without the optional "K" arrives as four elements and one written with
      # it arrives as five. Padding is what makes both readable.
      [min_raw, min_k, max_raw, max_k] = groups |> pad(4)
      range(min_raw, min_k, max_raw, max_k, interval, plain)
    end)
  end

  defp pad(groups, count), do: (groups ++ List.duplicate("", count)) |> Enum.take(count)

  defp range(min_raw, min_k, max_raw, max_k, interval, plain) do
    with {:ok, min} <- amount(scaled(min_raw, min_k, interval), interval),
         {:ok, max} <- amount(scaled(max_raw, max_k, interval), interval),
         true <- min <= max do
      %{"min" => min, "max" => max, "currency" => currency(plain), "interval" => interval}
    else
      _ -> nil
    end
  end

  @doc """
  A pay range from an Ashby `compensation` object.

  Ashby states it as tiers of components; a `Salary` component carries
  `minValue`/`maxValue`/`interval` directly, so read those rather than parsing
  the summary string. The summary is the fallback for boards that publish only
  the prose (`"$220K – $300K • Offers Equity"`).
  """
  @spec from_compensation(map() | nil) :: map() | nil
  def from_compensation(%{"compensationTiers" => tiers} = compensation) when is_list(tiers) do
    tiers
    |> Enum.flat_map(&(&1["components"] || []))
    |> Enum.find_value(&component_range/1)
    |> case do
      nil -> extract(compensation["compensationTierSummary"])
      range -> range
    end
  end

  def from_compensation(%{"compensationTierSummary" => summary} = _compensation),
    do: extract(summary)

  def from_compensation(_), do: nil

  defp component_range(%{"compensationType" => "Salary"} = component) do
    min = component["minValue"]
    max = component["maxValue"]

    if is_number(min) and is_number(max) and min > 0 and max >= min do
      %{
        "min" => trunc(min),
        "max" => trunc(max),
        "currency" => component["currencyCode"] || "USD",
        "interval" => interval(component["interval"])
      }
    end
  end

  defp component_range(_), do: nil

  defp interval(value) when is_binary(value) do
    case String.downcase(value) do
      "year" -> "year"
      "hour" -> "hour"
      other -> other
    end
  end

  defp interval(_), do: "year"

  defp scaled(raw, k, interval) do
    # A range ending a sentence arrives as "150,000." — the trailing period is
    # punctuation, not a decimal, and `Float.parse/1` answers `{150000.0, "."}`
    # for it, which reads as unmeasured.
    value =
      raw |> String.replace(",", "") |> strip_thousands() |> String.trim(".") |> String.trim()

    cond do
      k in ["k", "K"] -> value <> "000"
      # "$180 – $250" states the same range as "$180K – $250K". Only an annual
      # figure gets this reading: "$18 – $22 / hour" is eighteen dollars.
      interval == "year" and thousands?(value) -> value <> "000"
      true -> value
    end
  end

  # "$180.000" is one locale's thousands separator, not a decimal point.
  defp strip_thousands(value) do
    case String.split(value, ".") do
      [whole, fraction] when byte_size(fraction) == 3 -> whole <> fraction
      _ -> value
    end
  end

  defp thousands?(value) do
    case Float.parse(value) do
      {amount, ""} -> amount < 1_000
      _ -> false
    end
  end

  defp amount(raw, interval) when is_binary(raw) do
    case Float.parse(raw) do
      {value, ""} -> amount(value, interval)
      _ -> :error
    end
  end

  defp amount(value, "hour") when value >= @hourly_floor and value <= @hourly_ceiling,
    do: {:ok, trunc(value)}

  defp amount(value, "year") when value >= @annual_floor and value <= @annual_ceiling,
    do: {:ok, trunc(value)}

  defp amount(_, _), do: :error

  defp currency(plain) do
    cond do
      Regex.match?(~r/€/, plain) -> "EUR"
      Regex.match?(~r/£/, plain) -> "GBP"
      Regex.match?(~r/\bCAD\b/, plain) -> "CAD"
      true -> "USD"
    end
  end

  # `&amp;` is decoded first: a board page escapes its own markup, so a dash
  # arrives as `&amp;mdash;` and decoding in the other order leaves the literal
  # text "&mdash;" where a separator should be.
  defp decode_entities(text) do
    text
    |> String.replace("&amp;", "&")
    |> String.replace("&mdash;", "-")
    |> String.replace("&ndash;", "-")
    |> String.replace("&minus;", "-")
    |> String.replace("&nbsp;", " ")
    |> String.replace("&quot;", "\"")
    |> String.replace("&#39;", "'")
    |> String.replace("&apos;", "'")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
  end

  defp strip_tags(text), do: Regex.replace(~r/<[^>]*>/, text, " ")

  # `\s` covers newlines and tabs; the non-breaking space a board page uses is
  # not matched by `\s` without the `u` flag, so it is named explicitly.
  defp collapse(text), do: Regex.replace(~r/[ \t\r\n\x{00a0}]+/u, text, " ")
end
