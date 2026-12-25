RTL = ../rtl/interconnect/wattstone_axi_arbiter.sv ../rtl/slc/system_level_cache.sv ../rtl/wattstone_uncore.sv

test:
	verilator --binary --timing -j 0 -Wno-fatal --top-module tb_uncore $(RTL) tb_uncore.sv
	./obj_dir/Vtb_uncore

clean:
	rm -rf obj_dir
