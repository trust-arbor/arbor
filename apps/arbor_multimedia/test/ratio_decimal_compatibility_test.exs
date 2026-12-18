defmodule Arbor.Multimedia.RatioDecimalCompatibilityTest do
  use ExUnit.Case, async: true

  test "locked Ratio and Numbers handle finite Decimal 3 values" do
    assert Ratio.DecimalConversion.decimal_to_rational(Decimal.new("1.25")) ==
             Ratio.new(5, 4)

    assert Ratio.DecimalConversion.decimal_to_rational(Decimal.new("-1.2E+2")) ==
             Ratio.new(-120)

    assert Ratio.new(Decimal.new("1.25"), Decimal.new("0.5")) == Ratio.new(5, 2)
    assert Numbers.add(Ratio.new(1, 4), Decimal.new("0.5")) == Ratio.new(3, 4)
    assert Numbers.add(Decimal.new("1.25"), Decimal.new("0.5")) == Decimal.new("1.75")
  end
end
