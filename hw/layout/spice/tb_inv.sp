* FO4 inverter chain: propagation delay of the library
.* supplied for ngspice: ngspice -b tb_inv.sp
.include models.sp
.include stdcells.sp
VDD vdd 0 1.8
VIN in 0 PULSE(0 1.8 1n 50p 50p 2n 4n)
X1 in n1 vdd 0 INV
X2 n1 n2 vdd 0 INV
X3 n2 n3 vdd 0 INV
X4 n3 out vdd 0 INV
C1 out 0 20f
.tran 10p 10n
.measure tran tphl when v(out)=0.9 fall=1
.measure tran tplh when v(out)=0.9 rise=1
.end
