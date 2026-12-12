import Foundation

// vellum-bench: headless benchmarks and checks for Vellum.

let usage = """
    usage: vellum-bench COMMAND ARGS

    Checks
      inspect <pdf> [page]                   open time, text and links of a page
      diff <a.pdf> <b.pdf>                   pages whose fingerprints differ
      render <pdf> <outdir> [page]           PNGs, light and dark, at 2.6 px/pt
      reading <pdf> <out.png> [width] [n]    reading-mode layout time, and its first n pages stacked
      dl <pdf> <page> <outdir> [dilation]    a display list built from a PDF page against the page
      sprigdl <ldl> <ldf> <pdf> <page> [outdir]   a display list written by the engine against its PDF page
      gate <manifest> [--mean X] [--off Y] [--png DIR]   every page of an engine page check (JSON lines)
      sources <ldl> <ldf> <root>             each typeset line's source file and line, and whether its words are there
      synccheck <pdf> <page>                 a double-click on each line, through synctex edit, checked against the source

    Benchmarks (an 800×1000 pt view at 2× without a window)
      pages <pdf>                            render and text extraction per page
      firstpaint <pdf> [runs]                first image and sharp visible pages after opening
      live <base.pdf> <edit.pdf> <page> [runs] [--dark] [--image]   live PDF page updates
      revisions <base.pdf> <revisions.pdf>       replace page 1 with successive distinct pages
      dllive <base.pdf> <edit.pdf> <page> [runs] [--dark]           live display-list updates
    """

let args = CommandLine.arguments
guard args.count >= 3 else {
    print(usage)
    exit(2)
}

switch args[1] {
case "inspect": inspect(args)
case "diff": diff(args)
case "render": render(args)
case "reading": reading(args)
case "dl": displayListFromPDF(args)
case "sprigdl": engineDisplayList(args)
case "gate": gate(args)
case "sources": sources(args)
case "synccheck": synccheck(args)
case "pages": pages(args)
case "firstpaint": firstPaint(args)
case "live": live(args)
case "revisions": revisions(args)
case "dllive": displayListLive(args)
default:
    print(usage)
    exit(2)
}
