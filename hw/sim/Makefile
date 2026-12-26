UNCORE = ../rtl/interconnect/wattstone_axi_arbiter.sv ../rtl/slc/system_level_cache.sv ../rtl/wattstone_uncore.sv
GPUDIR = ../rtl/ip/tiny-gpu/src
GPU    = $(addprefix $(GPUDIR)/,alu.sv lsu.sv pc.sv registers.sv decoder.sv fetcher.sv scheduler.sv core.sv dispatch.sv dcr.sv controller.sv gpu.sv)
SOC    = ../rtl/cpu/wattcore_decompress.sv ../rtl/cpu/wattcore.sv ../rtl/soc/wattstone_clint.sv ../rtl/soc/wattstone_plic.sv ../rtl/soc/wattstone_uart.sv $(UNCORE) ../rtl/soc/wattstone_soc.sv ../rtl/soc/wattstone_gpu_mmio.sv ../rtl/soc/wattstone_npu.sv ../rtl/soc/wattstone_tpu.sv
FW     = ../../sw/firmware
CROSS ?= riscv64-unknown-elf-
VFLAGS = --binary --timing -j 0 -Wno-fatal --unroll-count 256 --unroll-stmts 100000

test: test-dts test-uncore test-soc test-isa

# The device tree must compile.
test-dts:
	dtc -I dts -O dtb -o wattstone.dtb ../../sw/linux/arch/riscv/boot/dts/wattstone.dts

test-uncore:
	verilator $(VFLAGS) --top-module tb_uncore --Mdir obj_uncore $(UNCORE) tb_uncore.sv
	./obj_uncore/Vtb_uncore

firmware.hex: $(FW)/start.S $(FW)/main.c $(FW)/link.ld
	$(CROSS)gcc -march=rv64imac_zicsr -mabi=lp64 -mcmodel=medany -O2 -ffreestanding -nostdlib -fno-tree-loop-distribute-patterns -T $(FW)/link.ld $(FW)/start.S $(FW)/main.c -o firmware.elf
	$(CROSS)objcopy -O binary firmware.elf firmware.bin
	python3 -c "d=open('firmware.bin','rb').read(); d+=bytes(-len(d)%32); print('\n'.join(d[i:i+32][::-1].hex() for i in range(0,len(d),32)))" > $@

test-soc: firmware.hex
	verilator $(VFLAGS) --top-module tb_soc --Mdir obj_soc $(SOC) tb_soc.sv $(GPU)
	./obj_soc/Vtb_soc
	verilator $(VFLAGS) --top-module tb_soc -GICACHE=0 --Mdir obj_soc_noic $(SOC) tb_soc.sv $(GPU)
	./obj_soc_noic/Vtb_soc

# Official RISC-V instruction tests (checkout of riscv-software-src/riscv-tests).
RISCV_TESTS ?= riscv-tests

test-isa:
	verilator $(VFLAGS) --top-module tb_isa --Mdir obj_isa $(SOC) tb_isa.sv $(GPU)
	./run_isa.sh $(RISCV_TESTS) ./obj_isa/Vtb_isa $(CROSS)

clean:
	rm -rf obj_uncore obj_soc obj_soc_noic obj_isa isa wattstone.dtb firmware.elf firmware.bin firmware.hex
