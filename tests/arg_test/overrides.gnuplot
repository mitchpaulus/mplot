set encoding utf8
set terminal pngcairo size 1152,768 font "Helvetica,12" fontscale 2 pointscale 2 linewidth 0.500
set output "plot.svg"
set key off
$var1<<EOF
1 2
3 4
EOF
set datafile separator whitespace
plot $var1 using 1:2 axes x1y1 with points pt 6 linecolor "0x000000"  title "Series"
