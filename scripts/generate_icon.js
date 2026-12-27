#!/usr/bin/osascript -l JavaScript
ObjC.import("Cocoa");
ObjC.import("Foundation");

function renderFromSourceImagePNGData(srcImg, sizePx) {
  const rep = $.NSBitmapImageRep.alloc.initWithBitmapDataPlanesPixelsWidePixelsHighBitsPerSampleSamplesPerPixelHasAlphaIsPlanarColorSpaceNameBytesPerRowBitsPerPixel(
    null, sizePx, sizePx, 8, 4, true, false, $.NSCalibratedRGBColorSpace, 0, 0
  );
  const ctx = $.NSGraphicsContext.graphicsContextWithBitmapImageRep(rep);
  $.NSGraphicsContext.saveGraphicsState;
  $.NSGraphicsContext.setCurrentContext(ctx);
  ctx.shouldAntialias = true;
  ctx.imageInterpolation = $.NSImageInterpolationHigh;

  // Transparent canvas; MosaicPlay 4.png is a pre-framed 2048x2048 @ 300 PPI Liquid Glass squircle master
  $.NSColor.clearColor.set;
  $.NSRectFill($.NSMakeRect(0, 0, sizePx, sizePx));

  // Pass NSZeroRect as fromRect so AppKit draws 100% of the full pixel bitmap regardless of 300 DPI point size
  srcImg.drawInRectFromRectOperationFraction(
    $.NSMakeRect(0, 0, sizePx, sizePx),
    $.NSZeroRect,
    $.NSCompositingOperationSourceOver,
    1.0
  );

  $.NSGraphicsContext.restoreGraphicsState;
  return rep.representationUsingTypeProperties($.NSBitmapImageFileTypePNG, $({}));
}

function bytesToBase64(bytes) {
  const chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  let out = "";
  for (let i = 0; i < bytes.length; i += 3) {
    const b0 = bytes[i];
    const b1 = i + 1 < bytes.length ? bytes[i + 1] : 0;
    const b2 = i + 2 < bytes.length ? bytes[i + 2] : 0;
    const triple = (b0 << 16) | (b1 << 8) | b2;
    out += chars[(triple >> 18) & 63];
    out += chars[(triple >> 12) & 63];
    out += i + 1 < bytes.length ? chars[(triple >> 6) & 63] : "=";
    out += i + 2 < bytes.length ? chars[triple & 63] : "=";
  }
  return out;
}

function makeFourCCAndLenBytes(fourCC, len) {
  const bytes = [
    fourCC.charCodeAt(0) & 0xff,
    fourCC.charCodeAt(1) & 0xff,
    fourCC.charCodeAt(2) & 0xff,
    fourCC.charCodeAt(3) & 0xff,
    (len >>> 24) & 0xff,
    (len >>> 16) & 0xff,
    (len >>> 8) & 0xff,
    len & 0xff
  ];
  return $.NSData.alloc.initWithBase64EncodedStringOptions($(bytesToBase64(bytes)), 0);
}

function run(argv) {
  const outIcns = argv && argv.length > 0 ? argv[0] : "/tmp/AppIcon.icns";
  const cwd = ObjC.unwrap($.NSFileManager.defaultManager.currentDirectoryPath);
  const srcPath = argv && argv.length > 1 ? argv[1] : (cwd + "/icons/MosaicPlay 4.png");
  const previewPng = argv && argv.length > 2 ? argv[2] : null;

  const srcImg = $.NSImage.alloc.initWithContentsOfFile($(srcPath));
  if (!srcImg || srcImg.isNil()) {
    throw new Error("Could not load icon source image: " + srcPath);
  }

  // Apple ICNS modern PNG-based icon types (16px through 1024px @2x Retina)
  const specs = [
    ["icp4", 16],
    ["icp5", 32],
    ["ic11", 32],
    ["icp6", 64],
    ["ic12", 64],
    ["ic07", 128],
    ["ic13", 256],
    ["ic08", 256],
    ["ic14", 512],
    ["ic09", 512],
    ["ic10", 1024]
  ];

  const pngBySize = {};
  const chunks = [];
  let totalSize = 8;

  for (let i = 0; i < specs.length; i++) {
    const fourCC = specs[i][0];
    const px = specs[i][1];
    if (!pngBySize[px]) {
      pngBySize[px] = renderFromSourceImagePNGData(srcImg, px);
    }
    const pngData = pngBySize[px];
    const chunkLen = 8 + Number(pngData.length);
    chunks.push({ fourCC, pngData, chunkLen });
    totalSize += chunkLen;
  }

  if (previewPng && pngBySize[512]) {
    pngBySize[512].writeToFileAtomically($(previewPng), false);
  }

  const out = $.NSMutableData.dataWithCapacity(totalSize);
  out.appendData(makeFourCCAndLenBytes("icns", totalSize));
  for (let i = 0; i < chunks.length; i++) {
    out.appendData(makeFourCCAndLenBytes(chunks[i].fourCC, chunks[i].chunkLen));
    out.appendData(chunks[i].pngData);
  }

  out.writeToFileAtomically($(outIcns), true);
  return "OK:" + totalSize;
}
