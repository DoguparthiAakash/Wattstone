* Wattstone standard cells: transistor netlists
.lib models.sp

.subckt INV A OUT VDD GND
Mn0 OUT A GND 0 nmos W=0.96u L=0.20u
Mp1 OUT A VDD VDD pmos W=1.44u L=0.20u
.ends INV

.subckt NAND2 A B OUT VDD GND
Mn0 X A GND 0 nmos W=0.96u L=0.20u
Mn1 OUT B X 0 nmos W=0.96u L=0.20u
Mp2 OUT A VDD VDD pmos W=1.44u L=0.20u
Mp3 VDD B OUT VDD pmos W=1.44u L=0.20u
.ends NAND2

.subckt NAND3 A B C OUT VDD GND
Mn0 X A GND 0 nmos W=0.96u L=0.20u
Mn1 Y B X 0 nmos W=0.96u L=0.20u
Mn2 OUT C Y 0 nmos W=0.96u L=0.20u
Mp3 OUT A VDD VDD pmos W=1.44u L=0.20u
Mp4 VDD B OUT VDD pmos W=1.44u L=0.20u
Mp5 OUT C VDD VDD pmos W=1.44u L=0.20u
.ends NAND3

.subckt NOR2 A B OUT VDD GND
Mn0 OUT A GND 0 nmos W=0.96u L=0.20u
Mn1 GND B OUT 0 nmos W=0.96u L=0.20u
Mp2 X A VDD VDD pmos W=1.44u L=0.20u
Mp3 OUT B X VDD pmos W=1.44u L=0.20u
.ends NOR2

.subckt AOI21 A B C OUT VDD GND
Mn0 X A GND 0 nmos W=0.96u L=0.20u
Mn1 OUT B X 0 nmos W=0.96u L=0.20u
Mn2 X C OUT 0 nmos W=0.96u L=0.20u
Mp3 OUT A VDD VDD pmos W=1.44u L=0.20u
Mp4 Y B OUT VDD pmos W=1.44u L=0.20u
Mp5 VDD C Y VDD pmos W=1.44u L=0.20u
.ends AOI21

.subckt OAI21 A B C OUT VDD GND
Mn0 OUT A GND 0 nmos W=0.96u L=0.20u
Mn1 Y B OUT 0 nmos W=0.96u L=0.20u
Mn2 GND C Y 0 nmos W=0.96u L=0.20u
Mp3 X A VDD VDD pmos W=1.44u L=0.20u
Mp4 OUT B X VDD pmos W=1.44u L=0.20u
Mp5 X C OUT VDD pmos W=1.44u L=0.20u
.ends OAI21

.subckt LATCHC D CLK CLKb OUT VDD GND
Mn0 Y D GND 0 nmos W=0.96u L=0.20u
Mn1 OUT CLKb Y 0 nmos W=0.96u L=0.20u
Mp2 X D VDD VDD pmos W=1.44u L=0.20u
Mp3 OUT CLK X VDD pmos W=1.44u L=0.20u
.ends LATCHC

.subckt SRAM6T BL BLB WL VDD GND
Mn0 Q WL BL 0 nmos W=0.96u L=0.20u
Mn1 GND QB Q 0 nmos W=0.96u L=0.20u
Mn2 QB Q GND 0 nmos W=0.96u L=0.20u
Mn3 BLB WL QB 0 nmos W=0.96u L=0.20u
Mp4 Q QB VDD VDD pmos W=0.60u L=0.20u
Mp5 VDD Q QB VDD pmos W=0.60u L=0.20u
.ends SRAM6T
