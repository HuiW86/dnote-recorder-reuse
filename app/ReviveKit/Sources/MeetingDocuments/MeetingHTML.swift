import Foundation

extension MindMapExport {
    /// A self-contained, script-free map for recipients without an outliner.
    /// Only paths generated locally enter attributes. All meeting text is escaped.
    public static func html(title: String, tree: MeetingTree) -> String {
        func text(_ value: String) -> String {
            escape(SummaryMarkup.plain(value))
        }
        func branch(_ node: MeetingTree.Node) -> String {
            let link = ##"<a href="#s\##(node.id)">\##(text(node.label))</a>"##
            guard !node.children.isEmpty else { return "<li>\(link)</li>" }
            let nested = node.children.map(branch).joined()
            return "<li><details open><summary>\(link)</summary><ul>\(nested)</ul></details></li>"
        }
        let map = tree.roots.map(branch).joined()
        let body = tree.rows.map { node in
            let tag = "h\(node.depth + 1)"
            let points = node.items.map { point in
                let formatted = SummaryMarkup.runs(point).map { run in
                    run.bold ? "<strong>\(escape(run.text))</strong>" : escape(run.text)
                }.joined()
                return "<p>\(formatted)</p>"
            }.joined()
            return ##"<section id="s\##(node.id)"><\##(tag)>\##(text(node.label)) <a href="#map" aria-label="\##(text(title))">↑</a></\##(tag)>\##(points)</section>"##
        }.joined(separator: "\n")
        return """
        <!doctype html>
        <html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
        <title>\(text(title))</title>
        <style>
        *{box-sizing:border-box}html{scroll-padding-top:1rem}
        body{margin:auto;max-width:78rem;padding:clamp(1rem,4vw,3.5rem);font:1rem/1.75 system-ui,sans-serif;
        color:#20374a;background:#fcfdfd;overflow-wrap:anywhere}
        h1,h2,h3,h4{line-height:1.45;text-wrap:pretty}h1{font-size:clamp(1.55rem,4vw,2.2rem)}
        nav>ul{display:grid;gap:1.4rem;grid-template-columns:repeat(auto-fit,minmax(min(100%,18rem),1fr))}
        ul{list-style:none;padding:0;margin:0}nav>ul>li{--accent:#106963}nav>ul>li:nth-child(3n+2){--accent:#235689}
        nav>ul>li:nth-child(3n){--accent:#75458b}nav ul ul{border-left:2px solid #cedcdd;margin-left:.45rem;padding-left:1rem}
        nav li{color:var(--accent);padding:.18rem 0}nav>ul>li{border-top:3px solid;padding-top:.55rem}
        summary{cursor:pointer;padding-left:.15rem}a{color:inherit;text-decoration:none;padding:.38rem 0}
        nav a{display:inline-block;max-width:calc(100% - 1.4rem);vertical-align:top}
        nav>ul>li>details>summary>a,nav>ul>li>a{font-size:1.125rem;font-weight:700}
        a:hover,a:focus-visible{text-decoration:underline}main{max-width:48rem;margin:3rem auto}
        h2{margin:2.4rem 0 1rem;border-top:1px solid #cedcdd;padding-top:1.1rem}
        h3,h4{margin:1.4rem 0 .6rem;color:#146963}h4{font-size:1.025rem;color:#314d66}
        section:target{background:#eafaF6;outline:.6rem solid #eafaf6}p{margin:.7rem 0;white-space:pre-wrap}
        main a{color:#497177;font-size:.95rem;padding:.45rem}strong{color:#0b635c}
        @media print{main a,nav{display:none}main{margin:0}h2,h3,h4{break-after:avoid}}
        </style></head><body><nav id="map"><h1>\(text(title))</h1><ul>\(map)</ul></nav>
        <main>\(body)</main></body></html>
        """
    }
}
