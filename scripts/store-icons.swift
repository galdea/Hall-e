// Render the launcher geometry supplied by the mobile brand module. No source artwork is resampled.
import AppKit
struct Trace: Decodable {let tone:String; let x,top,radius,width:CGFloat}
struct Design: Decodable {let colors:[String:String];let traces:[Trace];let cx,cy,foot,end:CGFloat}
let config = try JSONDecoder().decode(Design.self,from:FileHandle.standardInput.readDataToEndOfFile())
let dir = URL(fileURLWithPath:CommandLine.arguments[1])
func color(_ key: String) -> CGColor {
    let hex = Int(config.colors[key]!.dropFirst(),radix:16)!
    return CGColor(srgbRed: CGFloat(hex >> 16)/255, green: CGFloat((hex >> 8)&255)/255, blue: CGFloat(hex&255)/255, alpha:1)
}
func render(_ n:Int, _ file:URL, mac:Bool) throws {
    let cs = CGColorSpace(name:CGColorSpace.sRGB)!
    let c = CGContext(data:nil,width:n,height:n,bitsPerComponent:8,bytesPerRow:0,space:cs,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale=CGFloat(n)/1024
    c.scaleBy(x:scale,y:scale)
    let edge:CGFloat = mac ? 100 : 0
    let tile = CGRect(x:edge,y:edge,width:1024-edge*2,height:1024-edge*2)
    let r:CGFloat=mac ? 185 : 0
    c.saveGState()
    if mac {c.setShadow(offset:CGSize(width:0,height:-18),blur:32,color:CGColor(gray:0,alpha:0.3))}
    let outline = CGPath(roundedRect:tile,cornerWidth:r,cornerHeight:r,transform:nil)
    c.addPath(outline); c.setFillColor(color("background"));c.fillPath()
    c.restoreGState()
    if mac {
        c.addPath(outline);c.clip()
        let gradient=CGGradient(colorsSpace:cs,colors:[CGColor(gray:1,alpha:0.08),CGColor(gray:0,alpha:0.22)] as CFArray,locations:[0,1])!
        c.drawLinearGradient(gradient,start:CGPoint(x:512,y:924),end:CGPoint(x:512,y:100),options:[])
    }
    c.translateBy(x:512,y:512)
    let s:CGFloat=mac ? 12.3 : 14
    c.scaleBy(x:s,y:-s);c.translateBy(x:-config.cx,y:-config.cy)
    c.setLineCap(.round)
    for t in config.traces {
        c.setStrokeColor(color(t.tone));c.setLineWidth(t.width)
        c.move(to:CGPoint(x:t.x,y:config.foot))
        c.addArc(tangent1End:CGPoint(x:t.x,y:t.top),tangent2End:CGPoint(x:config.end,y:t.top),radius:t.radius)
        c.addLine(to:CGPoint(x:config.end,y:t.top));c.strokePath()
    }
    let bytes=NSBitmapImageRep(cgImage:c.makeImage()!).representation(using:.png,properties:[:])!
    try bytes.write(to:file)
}
for size in [16,32,128,256,512] {
    for density in [1,2] {
        let name="icon_\(size)x\(size)"+(density==2 ? "@2x":"")+".png"
        try render(size*density,dir.appendingPathComponent(name),mac:true)
    }
}
try render(512, URL(fileURLWithPath:CommandLine.arguments[2]), mac:false)
