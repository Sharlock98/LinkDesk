import AppKit
let dir = URL(fileURLWithPath:".build/LinkDesk.iconset")
try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
for n in [16,32,128,256,512] {
    for factor in 1...2 {
        let side = n*factor
        let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:side,pixelsHigh:side,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        let context = NSGraphicsContext(bitmapImageRep:bitmap)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let scale = CGFloat(side)/1024
        context.cgContext.scaleBy(x:scale,y:scale)
        let tile = NSBezierPath(roundedRect:NSRect(x:75,y:75,width:874,height:874),xRadius:198,yRadius:198)
        let top = NSColor(srgbRed:0.29,green:0.66,blue:1,alpha:1)
        let bottom = NSColor(srgbRed:0.19,green:0.19,blue:0.79,alpha:1)
        NSGradient(starting:top,ending:bottom)!.draw(in:tile,angle:-60)
        NSColor.white.set()
        let screen = NSBezierPath(roundedRect:NSRect(x:226,y:345,width:572,height:398),xRadius:50,yRadius:50)
        screen.lineWidth = 56
        screen.stroke()
        let lines = NSBezierPath()
        lines.lineWidth = 55
        lines.lineJoinStyle = .round
        lines.lineCapStyle = .round
        lines.move(to:NSPoint(x:416,y:253)); lines.line(to:NSPoint(x:608,y:253))
        lines.move(to:NSPoint(x:512,y:260)); lines.line(to:NSPoint(x:512,y:333))
        lines.move(to:NSPoint(x:429,y:461)); lines.line(to:NSPoint(x:595,y:627))
        lines.move(to:NSPoint(x:452,y:627)); lines.line(to:NSPoint(x:595,y:627)); lines.line(to:NSPoint(x:595,y:484))
        lines.stroke()
        NSGraphicsContext.restoreGraphicsState()
        let suffix = factor == 1 ? "" : "@2x"
        let name = "icon_\(n)x\(n)\(suffix).png"
        try bitmap.representation(using:.png,properties:[:])!.write(to:dir.appendingPathComponent(name))
    }
}
