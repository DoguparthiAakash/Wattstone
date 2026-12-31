* Full-adder truth table (ngspice)
.include models.sp
.include stdcells.sp
.include blocks.sp
VDD vdd 0 1.8
VA a 0 DC 0
VB b 0 DC 0
VC c 0 DC 0
X1 c a b s cout vdd 0 FA
.control
foreach ain 0 1.8
  foreach bin 0 1.8
    foreach cin 0 1.8
      alter VA dc = $ain
      alter VB dc = $bin
      alter VC dc = $cin
      op
      echo A=$&ain B=$&bin CIN=$&cin S=$&v(s) COUT=$&v(cout)
    end
  end
end
.endc
.end
