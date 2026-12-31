* C2MOS D flip-flop: clock in a D pattern, watch Q
.include models.sp
.include stdcells.sp
.include blocks.sp
VDD vdd 0 1.8
VCLK clk 0 PULSE(0 1.8 2n 100p 100p 2n 4n)
VD d 0 PWL(0 0 3n 0 3.1n 1.8 7n 1.8 7.1n 0 12n 0 12.1n 1.8)
X1 clk d q vdd 0 DFF
C1 q 0 10f
.tran 50p 16n
.end
