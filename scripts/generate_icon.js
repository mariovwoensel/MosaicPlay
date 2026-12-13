#!/usr/bin/osascript -l JavaScript
ObjC.import("Cocoa");
ObjC.import("Foundation");

function rgba(r, g, b, a) {
  return $.NSColor.colorWithSRGBRedGreenBlueAlpha(r / 255, g / 255, b / 255, a);
}

// Smooth Apple-style superellipse (squircle) matching MosaicPlay.jpg's metallic rim
function makeSquirclePath(x, y, w, h, n) {
  const path = $.NSBezierPath.bezierPath;
  const cx = x + w * 0.5;
  const cy = y + h * 0.5;
  const rx = w * 0.5;
  const ry = h * 0.5;
  const steps = 360;
  const exp = 2.0 / (n || 5.2);

  for (let i = 0; i <= steps; i++) {
    const theta = (i / steps) * Math.PI * 2.0;
    const ct = Math.cos(theta);
    const st = Math.sin(theta);
    const px = cx + Math.sign(ct) * Math.pow(Math.abs(ct), exp) * rx;
    const py = cy + Math.sign(st) * Math.pow(Math.abs(st), exp) * ry;
    if (i === 0) path.moveToPoint($.NSMakePoint(px, py));
    else path.lineToPoint($.NSMakePoint(px, py));
  }
  path.closePath;
  return path;
}

function renderFromSourceImagePNGData(srcImg, sizePx) {
  const rep = $.NSBitmapImageRep.alloc.initWithBitmapDataPlanesPixelsWidePixelsHighBitsPerSampleSamplesPerPixelHasAlphaIsPlanarColorSpaceNameBytesPerRowBitsPerPixel(
    null, sizePx, sizePx, 8, 4, true, false, $.NSCalibratedRGBColorSpace, 0, 0
  );
  const ctx = $.NSGraphicsContext.graphicsContextWithBitmapImageRep(rep);
  $.NSGraphicsContext.saveGraphicsState;
  $.NSGraphicsContext.setCurrentContext(ctx);
  ctx.shouldAntialias = true;
  ctx.imageInterpolation = $.NSImageInterpolationHigh;

  const s = sizePx / 1024.0;

  // Transparent canvas
  $.NSColor.clearColor.set;
  $.NSRectFill($.NSMakeRect(0, 0, sizePx, sizePx));

  // Standard macOS icon grid proportions (824x824 centered inside 1024x1024)
  const pad = 100 * s;
  const box = 1024 * s - pad * 2;
  const squircle = makeSquirclePath(pad, pad, box, box, 4.8);

  // Subtle macOS Dock drop shadow beneath the squircle
  $.NSGraphicsContext.saveGraphicsState;
  const shadow = $.NSShadow.alloc.init;
  shadow.shadowOffset = $.NSMakeSize(0, -14 * s);
  shadow.shadowBlurRadius = 28 * s;
  shadow.shadowColor = rgba(0, 0, 0, 0.42);
  shadow.set;
  rgba(14, 16, 22, 1.0).setFill;
  squircle.fill;
  $.NSGraphicsContext.restoreGraphicsState;

  // Exact glass rim crop from 2048x2048 icons/MosaicPlay 2.jpeg (inset ~2px inside rim for zero white fringe)
  const imgW = Number(srcImg.size.width);
  const imgH = Number(srcImg.size.height);
  const scaleX = imgW / 2048.0;
  const scaleY = imgH / 2048.0;
  // Measured rim: left=327, right=1720, top=326, bottom=1720 -> AppKit bottom-up y = 2048 - 1719 = 329
  const srcRect = $.NSMakeRect(
    329 * scaleX,
    329 * scaleY,
    1390 * scaleX,
    1390 * scaleY
  );

  // Clip to squircle and draw cropped artwork at full high-quality resolution
  $.NSGraphicsContext.saveGraphicsState;
  squircle.addClip;
  srcImg.drawInRectFromRectOperationFraction(
    $.NSMakeRect(pad, pad, box, box),
    srcRect,
    $.NSCompositingOperationSourceOver,
    1.0
  );
  $.NSGraphicsContext.restoreGraphicsState;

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
  const srcPath = argv && argv.length > 1 ? argv[1] : (cwd + "/icons/MosaicPlay 3.jpg");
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
