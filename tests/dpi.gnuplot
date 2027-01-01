set encoding utf8
set terminal pngcairo size 1800,1200 font ",10" fontscale 3.125 pointscale 3.125 linewidth 0.781
set key off
$var1<<EOF
1 2
3 4
EOF
set datafile separator whitespace
plot $var1 using 1:2 axes x1y1 with points pt 6 linecolor "0x000000"  title "Series"
