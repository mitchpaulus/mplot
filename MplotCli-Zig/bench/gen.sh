#!/bin/sh
# Writes the benchmark scripts and data into the directory given as $1. Output is the same on every run.
set -e
dir=${1:?usage: gen.sh DIR}
mkdir -p "$dir"
cd "$dir"

cat > small.mplot <<'M'
start
1	2
2	4
3	3
end
ct "Small"
xl "X"
yl "Y"
g
M

# Two series with a legend, a title, labels and a time axis.
awk 'BEGIN { srand(7); print "date,supply,return"
  split("31 28 31 30", n, " ")
  for (m = 1; m <= 4; m++) for (d = 1; d <= n[m]; d++) { if (++k > 100) exit
    printf "2026-%02d-%02d,%.2f,%.2f\n", m, d, 55 + 8 * sin(k / 9) + rand() * 3, 68 + 6 * sin(k / 11 + 1) + rand() * 3 } }' > typical.csv
cat > typical.mplot <<'M'
f "typical.csv" *
x "date" *
y "supply" "return"
s "Supply air" "Return air"
line *
#004987 #C00000
tf "yyyy-mm-dd"
ct "Air Temperatures, AHU-1"
xl "Date"
yl "Temperature (F)"
g
M

awk 'BEGIN { srand(1); print "x\ty"
  for (i = 0; i < 200000; i++) printf "%d\t%.4f\n", i, sin(i / 9000) * 50 + rand() * 10 }' > line200k.tsv
head -n 500 line200k.tsv > line500.tsv
printf 'f "line500.tsv"\nx "x"\ny "y"\nline\nct "Line"\ng\n' > line500.mplot
printf 'f "line200k.tsv"\nx "x"\ny "y"\nline\nct "Line"\nxl "X"\ng\n' > line200k.mplot

awk 'BEGIN { srand(2); print "x\ty"
  for (i = 0; i < 200000; i++) { r = rand() * 6.2831853; d = rand(); printf "%.5f\t%.5f\n", d * cos(r), d * sin(r) } }' > scatter200k.tsv
printf 'f "scatter200k.tsv"\nx "x"\ny "y"\nct "Scatter"\n' > scatter200k.mplot

# A year of 15 minute readings, 8 columns, as exported from a building automation system.
awk 'BEGIN { srand(3); printf "time"; for (c = 1; c <= 8; c++) printf ",t%d", c; print ""
  split("31 28 31 30 31 30 31 31 30 31 30 31", n, " ")
  for (m = 1; m <= 12; m++) for (d = 1; d <= n[m]; d++) for (q = 0; q < 96; q++) {
    printf "2026-%02d-%02d %02d:%02d", m, d, int(q / 4), (q % 4) * 15
    for (c = 1; c <= 8; c++) printf ",%.2f", 60 + c * 4 + 8 * sin(q / 15.28) + rand() * 2
    print "" } }' > year.csv
cat > year8.mplot <<'M'
f "year.csv" *
x "time" *
y "t1" "t2" "t3" "t4" "t5" "t6" "t7" "t8"
s "T1" "T2" "T3" "T4" "T5" "T6" "T7" "T8"
line *
lw 2 *
#004987 #C00000 #19913A #FDC400 #54585A #7030A0 #00A0A0 #FF7F0E
tf "yyyy-mm-dd hh:nn"
yl "Temperature"
right
g
M
