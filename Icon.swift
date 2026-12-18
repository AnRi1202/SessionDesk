import Foundation
import CoreGraphics
import ImageIO

// 各サイズを原画から直接生成し、透明な縁も含めて ICNS に入れる。
func chunk(_ kind: String, _ bytes: Data) -> Data {
    var length = UInt32(bytes.count + 8).bigEndian
    return Data(kind.utf8) + withUnsafeBytes(of: &length) { Data($0) } + bytes
}

let path = URL(fileURLWithPath: CommandLine.arguments[1])
guard let source = CGImageSourceCreateWithURL(path as CFURL, nil),
      let original = CGImageSourceCreateImageAtIndex(source, 0, nil),
      original.width == original.height, original.width >= 1024 else {
    fatalError("1024px 以上の正方形の原画が必要です")
}
let types = [("icp4",16), ("ic11",32), ("icp5",32), ("ic12",64), ("ic07",128),
             ("ic13",256), ("ic08",256), ("ic14",512), ("ic09",512), ("ic10",1024)]
var chunks = Data()
for (kind,size) in types {
    let options: [CFString:Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: size,
        kCGImageSourceCreateThumbnailWithTransform: true
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
          image.width == size, image.height == size else { fatalError("アイコンの変換に失敗しました") }
    let encoded = NSMutableData()
    let dest = CGImageDestinationCreateWithData(encoded,"public.png" as CFString,1,nil)!
    CGImageDestinationAddImage(dest,image,nil)
    precondition(CGImageDestinationFinalize(dest))
    chunks += chunk(kind,encoded as Data)
}

let output = URL(fileURLWithPath: CommandLine.arguments[2])
try chunk("icns",chunks).write(to:output,options:.atomic)
