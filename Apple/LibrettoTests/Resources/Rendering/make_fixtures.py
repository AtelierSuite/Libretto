"""Writes the small Word documents RenderingTests draws and compares with
reference images. Each fixture is a function below that returns the body of
word/document.xml (and any pictures); run `python3 make_fixtures.py` to
rewrite every .docx in this folder. See README.md beside it."""
import os, struct, zipfile, zlib

HERE = os.path.dirname(os.path.abspath(__file__))

W = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
R = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
WP = "http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing"
A = "http://schemas.openxmlformats.org/drawingml/2006/main"
PIC = "http://schemas.openxmlformats.org/drawingml/2006/picture"
REL = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
WPS = "http://schemas.microsoft.com/office/word/2010/wordprocessingShape"
WPG = "http://schemas.microsoft.com/office/word/2010/wordprocessingGroup"

# Fonts every iOS and macOS install has, so the references don't depend on
# what happens to be installed.
STYLES = f"""<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:styles xmlns:w="{W}"><w:docDefaults><w:rPrDefault><w:rPr>\
<w:rFonts w:ascii="Georgia" w:hAnsi="Georgia" w:cs="Georgia"/><w:sz w:val="22"/></w:rPr></w:rPrDefault>\
<w:pPrDefault><w:pPr><w:spacing w:after="160" w:line="259" w:lineRule="auto"/></w:pPr></w:pPrDefault></w:docDefaults>\
<w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/></w:style>\
<w:style w:type="paragraph" w:styleId="Heading1"><w:name w:val="heading 1"/><w:basedOn w:val="Normal"/>\
<w:next w:val="Normal"/><w:pPr><w:keepNext/><w:spacing w:before="240"/><w:outlineLvl w:val="0"/></w:pPr>\
<w:rPr><w:rFonts w:ascii="Helvetica" w:hAnsi="Helvetica"/><w:b/><w:color w:val="1F3864"/><w:sz w:val="32"/></w:rPr></w:style>\
<w:style w:type="paragraph" w:styleId="ListParagraph"><w:name w:val="List Paragraph"/><w:basedOn w:val="Normal"/>\
<w:pPr><w:ind w:left="720"/></w:pPr></w:style>\
<w:style w:type="table" w:styleId="TableGrid"><w:name w:val="Table Grid"/><w:tblPr><w:tblBorders>\
<w:top w:val="single" w:sz="4" w:space="0" w:color="auto"/><w:left w:val="single" w:sz="4" w:space="0" w:color="auto"/>\
<w:bottom w:val="single" w:sz="4" w:space="0" w:color="auto"/><w:right w:val="single" w:sz="4" w:space="0" w:color="auto"/>\
<w:insideH w:val="single" w:sz="4" w:space="0" w:color="auto"/><w:insideV w:val="single" w:sz="4" w:space="0" w:color="auto"/>\
</w:tblBorders></w:tblPr></w:style></w:styles>"""

NUMBERING = f"""<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:numbering xmlns:w="{W}"><w:abstractNum w:abstractNumId="0">\
<w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="decimal"/><w:lvlText w:val="%1."/>\
<w:pPr><w:ind w:left="720" w:hanging="360"/></w:pPr></w:lvl></w:abstractNum>\
<w:abstractNum w:abstractNumId="1"><w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="bullet"/>\
<w:lvlText w:val="•"/><w:pPr><w:ind w:left="720" w:hanging="360"/></w:pPr></w:lvl></w:abstractNum>\
<w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num><w:num w:numId="2"><w:abstractNumId w:val="1"/></w:num></w:numbering>"""

LOREM = ("Libretto lays this paragraph out in lines and pages, and the test compares what it draws "
         "with the picture kept beside it. A change that moves a line, drops a picture or breaks a "
         "page somewhere new shows up as pixels that differ.")

LETTER = '<w:pgSz w:w="12240" w:h="15840"/><w:pgMar w:top="1440" w:right="1440" w:bottom="1440" ' \
         'w:left="1440" w:header="720" w:footer="720" w:gutter="0"/>'


def p(text, style=None, props="", run_props=""):
    ppr = (f'<w:pStyle w:val="{style}"/>' if style else "") + props
    return (f'<w:p>{"<w:pPr>" + ppr + "</w:pPr>" if ppr else ""}'
            f'<w:r>{"<w:rPr>" + run_props + "</w:rPr>" if run_props else ""}'
            f'<w:t xml:space="preserve">{text}</w:t></w:r></w:p>')


def runs(*pieces):
    """A paragraph of runs, each (text, run properties)."""
    return "<w:p>" + "".join(
        f'<w:r>{"<w:rPr>" + props + "</w:rPr>" if props else ""}<w:t xml:space="preserve">{text}</w:t></w:r>'
        for text, props in pieces) + "</w:p>"


def png(width, height, colour):
    """A plain picture of one colour, with a darker band across it, so its edges and placement show."""
    r, g, b = colour
    rows = b""
    for y in range(height):
        band = height // 3 <= y < 2 * height // 3
        pixel = bytes((r // 2, g // 2, b // 2)) if band else bytes((r, g, b))
        rows += b"\x00" + pixel * width
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xffffffff)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


# Fixtures. Each returns (body XML, final section XML, {media name: bytes}).

def text():
    body = (p("Text and lists", "Heading1")
            + runs(("Plain, ", ""), ("bold, ", "<w:b/>"), ("italic, ", "<w:i/>"),
                   ("underlined, ", '<w:u w:val="single"/>'), ("red, ", '<w:color w:val="C00000"/>'),
                   ("highlighted", '<w:highlight w:val="yellow"/>'), (" and larger.", '<w:sz w:val="32"/>'))
            + p(LOREM, props='<w:jc w:val="both"/>')
            + p("Centred.", props='<w:jc w:val="center"/>')
            + p("To the right.", props='<w:jc w:val="right"/>')
            + p("First numbered item", "ListParagraph", '<w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr>')
            + p("Second numbered item", "ListParagraph", '<w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr>')
            + p("A bullet", "ListParagraph", '<w:numPr><w:ilvl w:val="0"/><w:numId w:val="2"/></w:numPr>')
            + p("Indented and shaded, with a border.",
                props='<w:pBdr><w:left w:val="single" w:sz="24" w:space="4" w:color="2F5496"/></w:pBdr>'
                      '<w:shd w:val="clear" w:color="auto" w:fill="DEEAF6"/><w:ind w:left="720" w:right="720"/>')
            + p("In Helvetica.", run_props='<w:rFonts w:ascii="Helvetica" w:hAnsi="Helvetica"/>'))
    return body, f"<w:sectPr>{LETTER}</w:sectPr>", {}


def table():
    def cell(text, width, extra=""):
        return f'<w:tc><w:tcPr><w:tcW w:w="{width}" w:type="dxa"/>{extra}</w:tcPr>{p(text)}</w:tc>'
    restart, merged, span = '<w:vMerge w:val="restart"/>', '<w:vMerge/>', '<w:gridSpan w:val="2"/>'
    shade = '<w:shd w:val="clear" w:color="auto" w:fill="D9E2F3"/>'
    rows = (f'<w:tr><w:trPr><w:tblHeader/></w:trPr>{cell("Region", 3000, shade)}{cell("Quarter", 3000, shade)}'
            f'{cell("Total", 3000, shade)}</w:tr>'
            f'<w:tr>{cell("North", 3000, restart)}{cell("First", 3000)}{cell("1,200", 3000)}</w:tr>'
            f'<w:tr>{cell("", 3000, merged)}{cell("Second", 3000)}{cell("1,450", 3000)}</w:tr>'
            f'<w:tr>{cell("Across two columns", 6000, span)}{cell("2,650", 3000)}</w:tr>')
    body = (p("A table", "Heading1") + p("Before the table.")
            + '<w:tbl><w:tblPr><w:tblStyle w:val="TableGrid"/><w:tblW w:w="9000" w:type="dxa"/></w:tblPr>'
              '<w:tblGrid><w:gridCol w:w="3000"/><w:gridCol w:w="3000"/><w:gridCol w:w="3000"/></w:tblGrid>'
            + rows + "</w:tbl>" + p("After the table."))
    return body, f"<w:sectPr>{LETTER}</w:sectPr>", {}


def table_borders():
    """A thick outside border with thin dotted inside ones, a cell with only a line beneath it,
    one that has none, text centred and set at the foot of a tall row, and margins of the cell's own."""
    def border(name, val, size=4, colour="auto"):
        return f'<w:{name} w:val="{val}" w:sz="{size}" w:space="0" w:color="{colour}"/>'

    def cell(text, extra=""):
        return f'<w:tc><w:tcPr><w:tcW w:w="3000" w:type="dxa"/>{extra}</w:tcPr>{p(text)}</w:tc>'

    outside = "".join(border(side, "single", 18, "1F3864") for side in ("top", "left", "bottom", "right"))
    inside = border("insideH", "dotted", 4, "7F7F7F") + border("insideV", "dotted", 4, "7F7F7F")
    under = "<w:tcBorders>" + border("bottom", "double", 6, "C00000") + "</w:tcBorders>"
    bare = ("<w:tcBorders>" + "".join(f'<w:{side} w:val="nil"/>' for side in ("top", "left", "bottom", "right"))
            + "</w:tcBorders>")
    margins = ('<w:tcMar><w:top w:w="240" w:type="dxa"/><w:left w:w="480" w:type="dxa"/>'
               '<w:bottom w:w="240" w:type="dxa"/><w:right w:w="120" w:type="dxa"/></w:tcMar>')
    rows = (f'<w:tr>{cell("Thick outside")}{cell("Dotted inside")}{cell("A double line beneath", under)}</w:tr>'
            f'<w:tr><w:trPr><w:trHeight w:val="1200" w:hRule="atLeast"/></w:trPr>{cell("At the top")}'
            f'{cell("In the middle", "<w:vAlign w:val=" + chr(34) + "center" + chr(34) + "/>")}'
            f'{cell("At the foot", "<w:vAlign w:val=" + chr(34) + "bottom" + chr(34) + "/>")}</w:tr>'
            f'<w:tr>{cell("Margins of its own", margins)}{cell("No lines of its own", bare)}{cell("The last cell")}</w:tr>')
    plain = (f'<w:tr>{cell("No lines at all")}{cell("Only gridlines")}{cell("On screen")}</w:tr>')
    body = (p("Cell borders", "Heading1")
            + f'<w:tbl><w:tblPr><w:tblW w:w="9000" w:type="dxa"/><w:tblBorders>{outside}{inside}</w:tblBorders></w:tblPr>'
              '<w:tblGrid><w:gridCol w:w="3000"/><w:gridCol w:w="3000"/><w:gridCol w:w="3000"/></w:tblGrid>'
            + rows + "</w:tbl>" + p("A table with no lines:")
            + '<w:tbl><w:tblPr><w:tblW w:w="9000" w:type="dxa"/></w:tblPr>'
              '<w:tblGrid><w:gridCol w:w="3000"/><w:gridCol w:w="3000"/><w:gridCol w:w="3000"/></w:tblGrid>'
            + plain + "</w:tbl>" + p("After the tables."))
    return body, f"<w:sectPr>{LETTER}</w:sectPr>", {}


def pages():
    footer = '<w:footerReference w:type="default" r:id="rIdFooter"/>'
    body = (p("First page", "Heading1") + p(LOREM)
            + '<w:p><w:r><w:br w:type="page"/></w:r></w:p>'
            + p("Second page, after a page break", "Heading1") + p(LOREM)
            + p("The end of a portrait section.",
                props=f'<w:sectPr>{footer}{LETTER}</w:sectPr>')
            + p("A landscape section", "Heading1") + p(LOREM))
    landscape = ('<w:pgSz w:w="15840" w:h="12240" w:orient="landscape"/><w:pgMar w:top="1440" w:right="1440" '
                 'w:bottom="1440" w:left="1440" w:header="720" w:footer="720" w:gutter="0"/>')
    return body, f"<w:sectPr>{footer}{landscape}</w:sectPr>", {}


def floating_picture():
    def anchor(rid, ident, align, cx, cy):
        return (f'<w:r><w:drawing><wp:anchor distT="0" distB="0" distL="114300" distR="114300" simplePos="0" '
                f'relativeHeight="1" behindDoc="0" locked="0" layoutInCell="1" allowOverlap="1">'
                f'<wp:simplePos x="0" y="0"/><wp:positionH relativeFrom="margin"><wp:align>{align}</wp:align>'
                f'</wp:positionH><wp:positionV relativeFrom="paragraph"><wp:posOffset>0</wp:posOffset></wp:positionV>'
                f'<wp:extent cx="{cx}" cy="{cy}"/><wp:effectExtent l="0" t="0" r="0" b="0"/>'
                f'<wp:wrapSquare wrapText="bothSides"/><wp:docPr id="{ident}" name="Picture {ident}"/>'
                f'<wp:cNvGraphicFramePr/><a:graphic><a:graphicData uri="{PIC}"><pic:pic>'
                f'<pic:nvPicPr><pic:cNvPr id="{ident}" name="picture{ident}.png"/><pic:cNvPicPr/></pic:nvPicPr>'
                f'<pic:blipFill><a:blip r:embed="{rid}"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill>'
                f'<pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="{cx}" cy="{cy}"/></a:xfrm>'
                f'<a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr></pic:pic></a:graphicData></a:graphic>'
                f'</wp:anchor></w:drawing></w:r>')
    inline = ('<w:p><w:pPr><w:jc w:val="center"/></w:pPr><w:r><w:drawing><wp:inline distT="0" distB="0" distL="0" distR="0">'
              '<wp:extent cx="2540000" cy="635000"/><wp:docPr id="3" name="Picture 3"/><a:graphic>'
              f'<a:graphicData uri="{PIC}"><pic:pic><pic:nvPicPr><pic:cNvPr id="3" name="picture3.png"/><pic:cNvPicPr/>'
              '</pic:nvPicPr><pic:blipFill><a:blip r:embed="rIdImage2"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill>'
              '<pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="2540000" cy="635000"/></a:xfrm>'
              '<a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr></pic:pic></a:graphicData></a:graphic>'
              '</wp:inline></w:drawing></w:r></w:p>')
    body = (p("Pictures", "Heading1")
            + "<w:p>" + anchor("rIdImage1", 1, "left", 1270000, 1270000)
            + f'<w:r><w:t xml:space="preserve">Square wrapping on the left. {LOREM} {LOREM}</w:t></w:r></w:p>'
            + "<w:p>" + anchor("rIdImage2", 2, "right", 1524000, 1016000)
            + f'<w:r><w:t xml:space="preserve">Square wrapping on the right. {LOREM} {LOREM}</w:t></w:r></w:p>'
            + p("An inline picture, centred:") + inline)
    media = {"image1.png": png(40, 40, (220, 120, 40)), "image2.png": png(60, 40, (60, 140, 200))}
    return body, f"<w:sectPr>{LETTER}</w:sectPr>", media


def shapes():
    """One of each shape effect Libretto draws as Word does, each in its own paragraph under a caption,
    kept above and below text, as Word puts a shape under a line."""
    def anchor(ident, cx, cy, graphic, wrap="<wp:wrapTopAndBottom/>", align="center"):
        return (f'<w:p><w:r><w:drawing><wp:anchor distT="0" distB="0" distL="114300" distR="114300" simplePos="0" '
                f'relativeHeight="{ident}" behindDoc="0" locked="0" layoutInCell="1" allowOverlap="1">'
                f'<wp:simplePos x="0" y="0"/><wp:positionH relativeFrom="column"><wp:align>{align}</wp:align>'
                f'</wp:positionH><wp:positionV relativeFrom="paragraph"><wp:posOffset>0</wp:posOffset></wp:positionV>'
                f'<wp:extent cx="{cx}" cy="{cy}"/><wp:effectExtent l="0" t="0" r="0" b="0"/>{wrap}'
                f'<wp:docPr id="{ident}" name="Shape {ident}"/><wp:cNvGraphicFramePr/><a:graphic>{graphic}'
                f'</a:graphic></wp:anchor></w:drawing></w:r></w:p>')

    def text_box(text, size=20, colour="FFFFFF"):
        return ('<wps:txbx><w:txbxContent><w:p><w:pPr><w:jc w:val="center"/></w:pPr><w:r><w:rPr>'
                f'<w:rFonts w:ascii="Helvetica" w:hAnsi="Helvetica"/><w:color w:val="{colour}"/><w:sz w:val="{size}"/>'
                f'</w:rPr><w:t xml:space="preserve">{text}</w:t></w:r></w:p></w:txbxContent></wps:txbx>')

    def wsp(cx, cy, geometry, properties, text="", body="", transform="", x=0, y=0):
        body = body or '<wps:bodyPr rot="0" vert="horz" wrap="square" lIns="91440" tIns="45720" rIns="91440" bIns="45720" anchor="ctr"/>'
        return (f'<wps:wsp><wps:cNvSpPr/><wps:spPr><a:xfrm{transform}><a:off x="{x}" y="{y}"/><a:ext cx="{int(cx)}" cy="{int(cy)}"/>'
                f'</a:xfrm><a:prstGeom prst="{geometry}"><a:avLst/></a:prstGeom>{properties}</wps:spPr>{text}{body}</wps:wsp>')

    def shape(cx, cy, geometry, properties, text="", body="", transform=""):
        return f'<a:graphicData uri="{WPS}">{wsp(cx, cy, geometry, properties, text, body, transform)}</a:graphicData>'

    def solid(colour, alpha=None):
        inner = f'<a:alpha val="{alpha}"/>' if alpha else ""
        return f'<a:solidFill><a:srgbClr val="{colour}">{inner}</a:srgbClr></a:solidFill>'

    line = f'<a:ln w="12700">{solid("2F528F")}</a:ln>'
    inch = 914400
    gradient_shadow = shape(2 * inch, 0.6 * inch, "rect",
        '<a:gradFill rotWithShape="1"><a:gsLst><a:gs pos="0"><a:srgbClr val="1F4E79"/></a:gs>'
        '<a:gs pos="50000"><a:srgbClr val="5B9BD5"/></a:gs><a:gs pos="100000"><a:srgbClr val="DEEBF7"/></a:gs>'
        '</a:gsLst><a:lin ang="5400000" scaled="0"/></a:gradFill>' + line
        + '<a:effectLst><a:outerShdw blurRad="76200" dist="50800" dir="2700000" algn="tl" rotWithShape="0">'
          '<a:srgbClr val="000000"><a:alpha val="45000"/></a:srgbClr></a:outerShdw></a:effectLst>',
        text_box("Gradient and shadow"))
    radial = shape(1.4 * inch, 0.8 * inch, "ellipse",
        '<a:gradFill><a:gsLst><a:gs pos="0"><a:srgbClr val="FFD966"/></a:gs><a:gs pos="100000"><a:srgbClr val="C55A11"/>'
        '</a:gs></a:gsLst><a:path path="circle"><a:fillToRect l="50000" t="50000" r="50000" b="50000"/></a:path>'
        '</a:gradFill><a:ln><a:noFill/></a:ln>', text_box("Radial"))
    dashed = shape(2 * inch, 0.5 * inch, "roundRect", f'<a:noFill/><a:ln w="28575">{solid("C00000")}<a:prstDash val="dash"/></a:ln>')
    arrow_line = shape(2.5 * inch, 0, "straightConnector1",
        f'<a:ln w="25400">{solid("000000")}<a:headEnd type="triangle"/><a:tailEnd type="arrow"/></a:ln>')
    turned = shape(1.6 * inch, 0.5 * inch, "rect", solid("70AD47") + line, text_box("Turned 30°"), transform=' rot="1800000"')
    flipped = shape(1.4 * inch, 0.5 * inch, "rightArrow", solid("ED7D31") + line, transform=' flipH="1"')
    sideways = shape(0.5 * inch, 1.2 * inch, "rect", solid("7030A0") + line, text_box("Sideways"),
        '<wps:bodyPr rot="0" vert="vert270" wrap="square" lIns="91440" tIns="45720" rIns="91440" bIns="45720" anchor="ctr"/>')
    pattern = shape(2 * inch, 0.5 * inch, "rect",
        '<a:pattFill prst="wdDnDiag"><a:fgClr><a:srgbClr val="C00000"/></a:fgClr><a:bgClr><a:srgbClr val="FFF2CC"/>'
        '</a:bgClr></a:pattFill>' + line)
    star = shape(0.8 * inch, 0.8 * inch, "star5", solid("70AD47", 50000) + line
        + '<a:effectLst><a:glow rad="101600"><a:srgbClr val="70AD47"><a:alpha val="60000"/></a:srgbClr></a:glow></a:effectLst>')
    member = 0.7 * inch
    group = (f'<a:graphicData uri="{WPG}"><wpg:wgp><wpg:cNvGrpSpPr/><wpg:grpSpPr><a:xfrm><a:off x="0" y="0"/>'
             f'<a:ext cx="{int(2.8 * inch)}" cy="{int(member)}"/><a:chOff x="0" y="0"/>'
             f'<a:chExt cx="{int(2.8 * inch)}" cy="{int(member)}"/></a:xfrm></wpg:grpSpPr>'
             + wsp(member, member, "ellipse", solid("4472C4") + line, text_box("1"))
             + wsp(member, member, "triangle", solid("ED7D31") + line, text_box("2"), x=int(1.05 * inch))
             + wsp(member, member, "diamond", solid("A5A5A5") + line, text_box("3"), x=int(2.1 * inch))
             + '</wpg:wgp></a:graphicData>')
    flow = "".join(f'<w:p><w:pPr><w:spacing w:after="0"/></w:pPr><w:r><w:rPr><w:sz w:val="18"/></w:rPr><w:t xml:space="preserve">{words}</w:t></w:r></w:p>'
                   for words in ["Linked boxes: this starts in the left box,", "keeps going until it runs out of room,",
                                 "and carries on in the right-hand box,", "which has no text of its own."])
    box = '<a:prstGeom prst="rect"><a:avLst/></a:prstGeom>'
    linked_body = '<wps:bodyPr rot="0" vert="horz" wrap="square" lIns="91440" tIns="45720" rIns="91440" bIns="45720" anchor="t"/>'
    def linked(content):
        return (f'<a:graphicData uri="{WPS}"><wps:wsp><wps:cNvSpPr txBox="1"/><wps:spPr><a:xfrm><a:off x="0" y="0"/>'
                f'<a:ext cx="{int(1.8 * inch)}" cy="{int(0.55 * inch)}"/></a:xfrm>{box}{solid("FFFFFF")}'
                f'<a:ln w="9525">{solid("000000")}</a:ln></wps:spPr>{content}{linked_body}</wps:wsp></a:graphicData>')
    square = '<wp:wrapSquare wrapText="bothSides"/>'
    boxes = (anchor(12, int(1.8 * inch), int(0.55 * inch), linked(f'<wps:txbx id="1"><w:txbxContent>{flow}</w:txbxContent></wps:txbx>'),
                    square, "left")[:-len("</w:p>")]
             + anchor(13, int(1.8 * inch), int(0.55 * inch), linked('<wps:linkedTxbx id="1" seq="1"/>'), square, "right")
             [len("<w:p>"):])

    def caption(text):
        return p(text, props='<w:spacing w:after="0"/>')

    parts = [("Gradient down the shape, and a shadow down and to the right.", gradient_shadow, 2, 0.6),
             ("Out from a yellow middle to an orange edge.", radial, 1.4, 0.8),
             ("A dashed red outline, no fill.", dashed, 2, 0.5),
             ("A filled triangle at the left end, an open arrow at the right.", arrow_line, 2.5, 1 / 72),
             ("Turned 30° clockwise, its text with it.", turned, 1.6, 0.5),
             ("An arrow pointing right, flipped to point left.", flipped, 1.4, 0.5),
             ("Text running bottom to top.", sideways, 0.5, 1.2),
             ("Red stripes down to the right on pale yellow.", pattern, 2, 0.5),
             ("Half see-through, with a soft green glow.", star, 0.8, 0.8),
             ("A group: circle, triangle and diamond.", group, 2.8, 0.7)]
    body = p("Shapes", "Heading1")
    for index, (words, graphic, width, height) in enumerate(parts, 1):
        body += caption(words) + anchor(index, int(width * inch), int(height * inch), graphic)
    body += caption("Two linked text boxes, the text running from the left one into the right.") + boxes
    return body, f"<w:sectPr>{LETTER}</w:sectPr>", {}


def header():
    """A header with a logo, a rule beneath it and words pushed to the right, a watermark behind the page,
    and a footer whose table holds the document's name and page 1 of 1."""
    logo = ('<w:r><w:drawing><wp:inline distT="0" distB="0" distL="0" distR="0">'
            '<wp:extent cx="914400" cy="304800"/><wp:docPr id="1" name="Logo"/><a:graphic>'
            f'<a:graphicData uri="{PIC}"><pic:pic><pic:nvPicPr><pic:cNvPr id="1" name="logo.png"/><pic:cNvPicPr/>'
            '</pic:nvPicPr><pic:blipFill><a:blip r:embed="rIdLogo"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill>'
            '<pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="914400" cy="304800"/></a:xfrm>'
            '<a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr></pic:pic></a:graphicData></a:graphic>'
            '</wp:inline></w:drawing></w:r>')
    watermark = ('<w:r><w:pict><v:shape id="PowerPlusWaterMarkObject1" type="#_x0000_t136" '
                 'style="position:absolute;margin-left:0;margin-top:0;width:412pt;height:165pt;rotation:315;z-index:-251658752" '
                 'fillcolor="silver" stroked="f"><v:fill opacity=".5"/>'
                 '<v:textpath style="font-family:&quot;Helvetica&quot;;font-size:1pt" string="DRAFT"/></v:shape></w:pict></w:r>')
    head = (f'<w:hdr xmlns:w="{W}" xmlns:r="{R}" xmlns:wp="{WP}" xmlns:a="{A}" xmlns:pic="{PIC}" '
            'xmlns:v="urn:schemas-microsoft-com:vml">'
            '<w:p><w:pPr><w:pBdr><w:bottom w:val="single" w:sz="8" w:space="4" w:color="1F3864"/></w:pBdr>'
            '<w:tabs><w:tab w:val="right" w:pos="9360"/></w:tabs></w:pPr>' + logo
            + '<w:r><w:tab/></w:r><w:r><w:rPr><w:b/><w:color w:val="1F3864"/><w:sz w:val="28"/></w:rPr><w:t>Quarterly Report</w:t></w:r>'
            + watermark + '</w:p></w:hdr>')

    def cell(content, align):
        return (f'<w:tc><w:tcPr><w:tcW w:w="4680" w:type="dxa"/></w:tcPr><w:p><w:pPr><w:jc w:val="{align}"/></w:pPr>'
                f'{content}</w:p></w:tc>')

    def field(code):
        return (f'<w:r><w:fldChar w:fldCharType="begin"/></w:r><w:r><w:instrText>{code}</w:instrText></w:r>'
                '<w:r><w:fldChar w:fldCharType="separate"/></w:r><w:r><w:t>9</w:t></w:r><w:r><w:fldChar w:fldCharType="end"/></w:r>')
    foot = (f'<w:ftr xmlns:w="{W}"><w:tbl><w:tblPr><w:tblW w:w="9360" w:type="dxa"/><w:tblBorders>'
            '<w:top w:val="single" w:sz="4" w:space="0" w:color="7F7F7F"/></w:tblBorders></w:tblPr>'
            '<w:tblGrid><w:gridCol w:w="4680"/><w:gridCol w:w="4680"/></w:tblGrid><w:tr>'
            + cell('<w:r><w:rPr><w:i/><w:sz w:val="18"/></w:rPr><w:t>Confidential</w:t></w:r>', "left")
            + cell('<w:r><w:rPr><w:sz w:val="18"/></w:rPr><w:t xml:space="preserve">Page </w:t></w:r>' + field("PAGE")
                   + '<w:r><w:rPr><w:sz w:val="18"/></w:rPr><w:t xml:space="preserve"> of </w:t></w:r>'
                   + '<w:fldSimple w:instr=" NUMPAGES "><w:r><w:t>9</w:t></w:r></w:fldSimple>', "right")
            + '</w:tr></w:tbl><w:p/></w:ftr>')
    body = p("Headers and footers", "Heading1") + p(LOREM) + p(LOREM)
    section = ('<w:sectPr><w:headerReference w:type="default" r:id="rIdHeader1"/>'
               f'<w:footerReference w:type="default" r:id="rIdFooter2"/>{LETTER}</w:sectPr>')
    rels = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
            '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            f'<Relationship Id="rIdLogo" Type="{REL}/image" Target="media/logo.png"/></Relationships>')
    parts = {"word/header1.xml": head, "word/footer2.xml": foot, "word/_rels/header1.xml.rels": rels,
             "word/media/logo.png": png(90, 30, (31, 56, 100))}
    extra = [f'<Relationship Id="rIdHeader1" Type="{REL}/header" Target="header1.xml"/>',
             f'<Relationship Id="rIdFooter2" Type="{REL}/footer" Target="footer2.xml"/>']
    return body, section, {}, parts, extra


FIXTURES = {"header": header, "text": text, "table": table, "table-borders": table_borders, "pages": pages, "floating-picture": floating_picture, "shapes": shapes}


def write(name, body, section, media, parts=None, extra_rels=None):
    footer = (f'<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n<w:ftr xmlns:w="{W}">'
              '<w:p><w:pPr><w:jc w:val="center"/></w:pPr><w:r><w:t xml:space="preserve">Page </w:t></w:r>'
              '<w:r><w:fldChar w:fldCharType="begin"/></w:r><w:r><w:instrText>PAGE</w:instrText></w:r>'
              '<w:r><w:fldChar w:fldCharType="separate"/></w:r><w:r><w:t>1</w:t></w:r>'
              '<w:r><w:fldChar w:fldCharType="end"/></w:r></w:p></w:ftr>')
    # Shapes' prefixes, only where there are shapes, so the other documents stay as they were.
    shape_prefixes = f' xmlns:wps="{WPS}" xmlns:wpg="{WPG}"' if "<wps:" in body else ""
    document = (f'<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n<w:document xmlns:w="{W}" xmlns:r="{R}" '
                f'xmlns:wp="{WP}" xmlns:a="{A}" xmlns:pic="{PIC}"{shape_prefixes}><w:body>{body}{section}</w:body></w:document>')
    rels = [f'<Relationship Id="rIdStyles" Type="{REL}/styles" Target="styles.xml"/>',
            f'<Relationship Id="rIdNumbering" Type="{REL}/numbering" Target="numbering.xml"/>']
    overrides = [
        '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>',
        '<Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>',
        '<Override PartName="/word/numbering.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml"/>']
    if "rIdFooter" in body + section:
        rels.append(f'<Relationship Id="rIdFooter" Type="{REL}/footer" Target="footer1.xml"/>')
        overrides.append('<Override PartName="/word/footer1.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.footer+xml"/>')
    rels += extra_rels or []
    for part in parts or {}:
        kind = "header" if "/header" in part else "footer" if "/footer" in part else None
        if kind and part.endswith(".xml"):
            overrides.append(f'<Override PartName="/{part}" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.{kind}+xml"/>')
    for index, media_name in enumerate(sorted(media), 1):
        rels.append(f'<Relationship Id="rIdImage{index}" Type="{REL}/image" Target="media/{media_name}"/>')
    content_types = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
                     '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
                     '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
                     '<Default Extension="xml" ContentType="application/xml"/>'
                     '<Default Extension="png" ContentType="image/png"/>' + "".join(overrides) + '</Types>')
    package_rels = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
                    '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
                    f'<Relationship Id="rId1" Type="{REL}/officeDocument" Target="word/document.xml"/></Relationships>')
    document_rels = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
                     '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
                     + "".join(rels) + '</Relationships>')
    path = os.path.join(HERE, name + ".docx")
    # A fixed date on every entry, so rewriting a fixture that hasn't changed leaves the file the same.
    def entry(archive, part, data):
        info = zipfile.ZipInfo(part, date_time=(2026, 1, 1, 0, 0, 0))
        info.compress_type = zipfile.ZIP_DEFLATED
        archive.writestr(info, data)
    with zipfile.ZipFile(path, "w") as archive:
        entry(archive, "[Content_Types].xml", content_types)
        entry(archive, "_rels/.rels", package_rels)
        entry(archive, "word/document.xml", document)
        entry(archive, "word/_rels/document.xml.rels", document_rels)
        entry(archive, "word/styles.xml", STYLES)
        entry(archive, "word/numbering.xml", NUMBERING)
        if "rIdFooter" in body + section:
            entry(archive, "word/footer1.xml", footer)
        for media_name, data in media.items():
            entry(archive, "word/media/" + media_name, data)
        for part, data in (parts or {}).items():
            entry(archive, part, data)
    print("wrote", path)


if __name__ == "__main__":
    for name, make in FIXTURES.items():
        write(name, *make())
