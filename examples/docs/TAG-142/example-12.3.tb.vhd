-- Testbench for TAG-142 (AND142), generated from example-12.3.tb.vec.
-- Drives inputs per row, waits for the output to become valid, checks
-- the symbol ID against the expected value.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.matterscript_ncl.all;

entity example_12_3_tb is
end example_12_3_tb;

architecture sim of example_12_3_tb is
  signal x         : ncl_signal;
  signal y         : ncl_signal;
  signal ms_result : ncl_signal;

  constant SETTLE : time := 5 ns;
begin
  dut : entity work.and142_network
    port map (
      x         => x,
      y         => y,
      ms_result => ms_result
    );

  check : process
    procedure drive(a : integer; b : integer; expected : integer) is
      variable got : integer;
    begin
      x <= data_value(a);
      y <= data_value(b);
      wait for SETTLE;
      if valid_of(ms_result) /= '1' then
        report "x=" & integer'image(a) & " y=" & integer'image(b)
             & ": ms_result never became valid"
          severity failure;
      end if;
      got := to_integer(unsigned(ms_result(2 downto 1)));
      if got /= expected then
        report "x=" & integer'image(a) & " y=" & integer'image(b)
             & ": ms_result got " & integer'image(got)
             & ", want " & integer'image(expected)
          severity failure;
      end if;
    end procedure;
  begin
    report "tb started" severity warning;
    drive(0, 0, 0);
    drive(0, 1, 0);
    drive(1, 0, 0);
    drive(1, 1, 1);
    report "and142_tb: all 4 rows passed" severity note;
    std.env.stop;
  end process;
end sim;