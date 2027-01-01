//! The text of `mplot --help`.

pub const text =
    \\mplot - plotting DSL
    \\
    \\USAGE:
    \\mplot [-c] [-s STRING]* [OVERRIDES] FILE
    \\mplot -d FILE
    \\mplot -h | --help
    \\mplot --headers FILE
    \\mplot keywords
    \\mplot lsp
    \\mplot -V | --version
    \\
    \\Draws the plots of FILE, or of standard input if FILE is - or missing. Each plot goes to the file named by its
    \\'out'. Without 'out' it goes to standard output, or if that is a terminal, to a file named after the script.
    \\
    \\OPTIONS
    \\ -c        Draw the plots. This is the default.
    \\ -d        Print dependencies
    \\ -s STRING Add a string argument (used as sargXX in code)
    \\
    \\OVERRIDES
    \\These win over what the file sets, for every plot in the file.
    \\ --dpi INT          Dots per inch of png and svg output (as 'dpi', default 384). No effect on eps.
    \\ --font-name NAME   Font name (as 'font')
    \\ --font-size INT    Font size in points (as 'fs')
    \\ --output-type TYPE png, svg, or eps. A file named by 'out' is used as written.
    \\
    \\COMMANDS
    \\ keywords  Print every keyword as KIND<tab>KEYWORD, for editor syntax files.
    \\ lsp       Run the language server over stdin/stdout.
    \\
    \\
    \\Example syntax:
    \\f "file.tsv"
    \\font "Arial"
    \\w 6
    \\h 3-1/2 {- Rational numbers are used -}
    \\fs 8 {- fontsize -}
    \\dpi 300
    \\out "plot.png"
    \\
    \\{- data formats -}
    \\sep "," {- or -}
    \\tab
    \\,
    \\
    \\ct "Chart Title"
    \\
    \\xl "X Axis Label"
    \\yl "Y Axis Label"
    \\
    \\x 1 {- x column -}
    \\y 2 {- y column -}
    \\{- Can also do it by name -}
    \\
    \\g {- grid -}
    \\
    \\xr 0:100 {- x range -}
    \\xr * 100 {- automatic at one end -}
    \\xr 0 *
    \\yr 0 to 10
    \\
    \\{- marker types -}
    \\o plus square filledcircle filledsquare
    \\
    \\s "Series 1" "Series 2"
    \\
    \\lw 2 {- line width -}
    \\dt ".-" "--" {- dash types -}
    \\text "My Label" 10 20 {- place a text annotation -}
    \\arrow 10 20 30 35 {- draw an arrow annotation -}
    \\xhighlight 10 20 {- shade a background band between x=10 and x=20, light gray by default -}
    \\xhighlight 2024-01-01 2024-01-02T12:00 #ffe0e0 {- datetime bounds, optional color (aliases: highlightx xrect rectx) -}
    \\yhighlight 0 5 rgb 200 230 255 {- horizontal band (aliases: highlighty yrect recty) -}
    \\
    \\{- time axis settings -}
    \\time
    \\tf "%Y-%m-%d"
    \\isodate {- for "%Y-%m-%d" -}
    \\
    \\{- legend locations -}
    \\top right ul upperleft ur upperright
    \\
    \\{- colors -}
    \\#000000 {- hex -}
    \\rgb 123 124 125 {- rgb -}
    \\red green blue black orange ccblue ccgray ccmaroon ccgreen ccyellow {- named -}
    \\
;
