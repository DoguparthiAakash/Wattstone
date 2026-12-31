RTL    = ../rtl
UNCORE = $(RTL)/fabric/wattstone_axi_arbiter.sv $(RTL)/fabric/system_level_cache.sv $(RTL)/fabric/wattstone_uncore.sv
# Every source file of the chip is listed once, in hw/rtl/files.f.
SOC    = $(addprefix $(RTL)/,$(shell cat $(RTL)/files.f))
FW     = ../../sw/firmware
CROSS ?= riscv64-unknown-elf-
VFLAGS = --binary --timing -j 0 -Wno-fatal --unroll-count 256 --unroll-stmts 100000

test: test-dts test-uncore test-gpu test-qpu test-fpu test-soc test-isa bench

# The device tree must compile.
test-dts:
	dtc -I dts -O dtb -o wattstone.dtb ../../sw/linux/arch/riscv/boot/dts/wattstone.dts

# Speed of the CPU with and without its data cache and fetch-ahead.
bench:
	verilator $(VFLAGS) --top-module tb_isa -GSETS=256 -GWAYS=4 -GDCACHE=0 -GFASTFETCH=0 --Mdir obj_bench_before $(SOC) tb_isa.sv
	verilator $(VFLAGS) --top-module tb_isa -GSETS=256 -GWAYS=4 --Mdir obj_bench_after $(SOC) tb_isa.sv
	./run_bench.sh ./obj_bench_before/Vtb_isa ./obj_bench_after/Vtb_isa $(CROSS) > bench.md
	cat bench.md

# The GPU on its own: kernels with branches, part blocks, errors and aborts,
# compared with the JavaScript model.
GPU_JOBS ?= 300
test-gpu:
	node gen_gpu_vectors.js $(GPU_JOBS) > gpu_vectors.txt
	verilator $(VFLAGS) --top-module tb_gpu --Mdir obj_gpu $(RTL)/gpu/wattstone_gpu.sv tb_gpu.sv
	./obj_gpu/Vtb_gpu +vectors=gpu_vectors.txt

# The quantum-like unit on its own, compared with the JavaScript model.
test-qpu:
	node gen_qpu_vectors.js > qpu_vectors.txt
	verilator $(VFLAGS) --top-module tb_qpu --Mdir obj_qpu $(RTL)/quantum/wattstone_qcore.sv $(RTL)/quantum/wattstone_qpu.sv tb_qpu.sv
	./obj_qpu/Vtb_qpu +vectors=qpu_vectors.txt

# The floating-point unit against the JavaScript one, which computes exactly.
FPU_VECTORS ?= 400000
test-fpu:
	node gen_fpu_vectors.js $(FPU_VECTORS) > fpu_vectors.txt
	verilator $(VFLAGS) --top-module tb_fpu --Mdir obj_fpu $(RTL)/cpu/wattcore_fpu.sv tb_fpu.sv
	./obj_fpu/Vtb_fpu +vectors=fpu_vectors.txt

test-uncore:
	verilator $(VFLAGS) --top-module tb_uncore --Mdir obj_uncore $(UNCORE) tb_uncore.sv
	./obj_uncore/Vtb_uncore

firmware.hex: $(FW)/start.S $(FW)/main.c $(FW)/link.ld
	$(CROSS)gcc -march=rv64imac_zicsr -mabi=lp64 -mcmodel=medany -O2 -ffreestanding -nostdlib -fno-tree-loop-distribute-patterns -T $(FW)/link.ld $(FW)/start.S $(FW)/main.c -o firmware.elf
	$(CROSS)objcopy -O binary firmware.elf firmware.bin
	python3 -c "d=open('firmware.bin','rb').read(); d+=bytes(-len(d)%32); print('\n'.join(d[i:i+32][::-1].hex() for i in range(0,len(d),32)))" > $@

test-soc: firmware.hex
	verilator $(VFLAGS) --top-module tb_soc --Mdir obj_soc $(SOC) tb_soc.sv
	./obj_soc/Vtb_soc
	verilator $(VFLAGS) --top-module tb_soc -GICACHE=0 --Mdir obj_soc_noic $(SOC) tb_soc.sv
	./obj_soc_noic/Vtb_soc

# Boot real firmware: OpenSBI, then a small supervisor-mode payload.
# OPENSBI is a checkout of riscv-software-src/opensbi.
OPENSBI ?= opensbi
SBI_CROSS ?= riscv64-linux-gnu-
SW = ../../sw
DTS = $(SW)/linux/arch/riscv/boot/dts/wattstone.dts

payload.bin: $(SW)/boot_test/start.S $(SW)/boot_test/main.c $(SW)/boot_test/link.ld
	$(CROSS)gcc -march=rv64imac_zicsr -mabi=lp64 -mcmodel=medany -O2 -ffreestanding -nostdlib -fno-tree-loop-distribute-patterns -T $(SW)/boot_test/link.ld $(SW)/boot_test/start.S $(SW)/boot_test/main.c -o payload.elf
	$(CROSS)objcopy -O binary payload.elf $@

# For simulation the serial port's clock is lowered in the device tree, so
# that 115200 baud means divisor 1 and printing takes few cycles.
boot.dtb: $(DTS)
	sed 's/clock-frequency = <50000000>/clock-frequency = <1843200>/' $(DTS) | dtc -I dts -O dtb -p 4096 -o $@ -

boot.hex: payload.bin boot.dtb
	$(MAKE) -C $(OPENSBI) O=$(CURDIR)/obj_sbi PLATFORM=generic CROSS_COMPILE=$(SBI_CROSS) \
	    PLATFORM_RISCV_XLEN=64 PLATFORM_RISCV_ISA=rv64imac_zicsr_zifencei PLATFORM_RISCV_ABI=lp64 \
	    FW_PAYLOAD_PATH=$(CURDIR)/payload.bin FW_FDT_PATH=$(CURDIR)/boot.dtb \
	    FW_PAYLOAD_FDT_OFFSET=0x400000
	python3 -c "d=open('obj_sbi/platform/generic/firmware/fw_payload.bin','rb').read(); d+=bytes(-len(d)%32); print('\n'.join(d[i:i+32][::-1].hex() for i in range(0,len(d),32)))" > $@

test-boot: boot.hex
	verilator $(VFLAGS) --top-module tb_boot --Mdir obj_boot $(SOC) tb_boot.sv
	./obj_boot/Vtb_boot | tee boot.log
	grep -q 'OpenSBI v' boot.log
	grep -q 'payload: all checks passed' boot.log
	grep -q 'BOOT PASS' boot.log

# Boot Linux. LINUX is a kernel source tree; 64 MB of DRAM is simulated.
LINUX ?= linux

linux/Image: $(SW)/linux_boot/build.sh $(SW)/linux_boot/init.c $(SW)/linux_boot/wattstone.config
	$(SW)/linux_boot/build.sh $(LINUX) obj_linux
	mkdir -p linux && cp obj_linux/arch/riscv/boot/Image $@

linux/boot.dtb: $(DTS)
	mkdir -p linux
	sed -e 's/clock-frequency = <50000000>/clock-frequency = <1843200>/' \
	    -e 's/0x0 0x10000000>;   \/\* 256 MB \*\//0x0 0x04000000>;/' $(DTS) | dtc -I dts -O dtb -p 4096 -o $@ -

linux/boot.hex: linux/Image linux/boot.dtb
	$(MAKE) -C $(OPENSBI) O=$(CURDIR)/linux/sbi PLATFORM=generic CROSS_COMPILE=$(SBI_CROSS) \
	    PLATFORM_RISCV_XLEN=64 PLATFORM_RISCV_ISA=rv64imac_zicsr_zifencei PLATFORM_RISCV_ABI=lp64 \
	    FW_PAYLOAD_PATH=$(CURDIR)/linux/Image FW_FDT_PATH=$(CURDIR)/linux/boot.dtb \
	    FW_PAYLOAD_FDT_OFFSET=0x2000000
	python3 -c "d=open('linux/sbi/platform/generic/firmware/fw_payload.bin','rb').read(); d+=bytes(-len(d)%32); print('\n'.join(d[i:i+32][::-1].hex() for i in range(0,len(d),32)))" > $@

test-linux: linux/boot.hex
	verilator $(VFLAGS) -O3 --x-assign fast --x-initial fast -CFLAGS -O3 -GMEM_LOG2=21 --top-module tb_boot --Mdir obj_boot_linux $(SOC) tb_boot.sv
	./obj_boot_linux/Vtb_boot +hex=linux/boot.hex "+marker=wattstone-init: done" +max-cycles=2000000000 | tee linux.log
	grep -q 'wattstone-init: done' linux.log
	grep -q 'BOOT PASS' linux.log

# Official RISC-V instruction tests (checkout of riscv-software-src/riscv-tests).
RISCV_TESTS ?= riscv-tests

test-isa:
	verilator $(VFLAGS) --top-module tb_isa --Mdir obj_isa $(SOC) tb_isa.sv
	./run_isa.sh $(RISCV_TESTS) ./obj_isa/Vtb_isa $(CROSS)

clean:
	rm -rf linux obj_linux obj_boot_linux linux.log obj_boot obj_sbi payload.elf payload.bin boot.dtb boot.hex boot.log obj_uncore obj_soc obj_soc_noic obj_isa obj_fpu fpu_vectors.txt obj_bench_before obj_bench_after bench bench.md obj_gpu gpu_vectors.txt obj_qpu qpu_vectors.txt isa wattstone.dtb firmware.elf firmware.bin firmware.hex
