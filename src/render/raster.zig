//! wrlib (Window Maker's raster graphics library, 0.96.0) ported to Zig:
//! RGB/RGBA images, gradients, bevels, drawing, combining, scaling, colour
//! parsing and image loading. Output matches libwraster byte for byte on
//! the same inputs (see raster/golden_test.zig).

const image = @import("raster/image.zig");
const draw = @import("raster/draw.zig");
const gradient = @import("raster/gradient.zig");
const scale = @import("raster/scale.zig");
const color = @import("raster/color.zig");
const load = @import("raster/load.zig");

pub const Image = image.Image;
pub const Color = image.Color;
pub const Format = image.Format;
pub const Error = image.Error;
pub const Bevel = image.Bevel;

pub const cloneImage = image.cloneImage;
pub const getSubImage = image.getSubImage;
pub const combineImages = image.combineImages;
pub const combineImagesWithOpaqueness = image.combineImagesWithOpaqueness;
pub const combineArea = image.combineArea;
pub const combineAreaWithOpaqueness = image.combineAreaWithOpaqueness;
pub const copyArea = image.copyArea;
pub const combineImageWithColor = image.combineImageWithColor;
pub const combineAlpha = image.combineAlpha;
pub const makeTiledImage = image.makeTiledImage;
pub const makeCenteredImage = image.makeCenteredImage;
pub const fillImage = image.fillImage;
pub const clearImage = image.clearImage;
pub const lightImage = image.lightImage;
pub const bevelImage = image.bevelImage;
pub const bevelImageThick = image.bevelImageThick;
pub const toCanvas = image.toCanvas;

pub const PixelOperation = draw.PixelOperation;
pub const CoordinatesMode = draw.CoordinatesMode;
pub const Point = draw.Point;
pub const Segment = draw.Segment;
pub const getPixel = draw.getPixel;
pub const putPixel = draw.putPixel;
pub const putPixels = draw.putPixels;
pub const operatePixel = draw.operatePixel;
pub const operatePixels = draw.operatePixels;
pub const drawLine = draw.drawLine;
pub const drawLines = draw.drawLines;
pub const operateLine = draw.operateLine;
pub const operateLines = draw.operateLines;
pub const operateRectangle = draw.operateRectangle;
pub const drawSegments = draw.drawSegments;
pub const operateSegments = draw.operateSegments;

pub const GradientStyle = gradient.GradientStyle;
pub const renderGradient = gradient.renderGradient;
pub const renderMultiGradient = gradient.renderMultiGradient;
pub const renderInterwovenGradient = gradient.renderInterwovenGradient;

pub const ImageCache = @import("raster/cache.zig");

pub const ScalingFilter = scale.ScalingFilter;
pub const scaleImage = scale.scaleImage;
pub const smoothScaleImage = scale.smoothScaleImage;

pub const Rgb16 = color.Rgb16;
pub const HsvColor = color.HsvColor;
pub const parseColor = color.parseColor;
pub const parseColor16 = color.parseColor16;
pub const rgbToHsv = color.rgbToHsv;
pub const hsvToRgb = color.hsvToRgb;

pub const LoadError = load.LoadError;
pub const LoadOptions = load.LoadOptions;
pub const FileFormat = load.FileFormat;
pub const loadImage = load.loadImage;
pub const decodeImage = load.decodeImage;
pub const savePng = load.savePng;
pub const savePngText = load.savePngText;
pub const identifyFormat = load.identifyFormat;
pub const formatName = load.formatName;
pub const pngScreenGammaFromEnv = load.pngScreenGammaFromEnv;
pub const loadXpm = @import("raster/load_xpm.zig").loadXpm;
pub const loadPpm = @import("raster/load_ppm.zig").loadPpm;
/// A fast blur of a shrunk picture, for lock and login screens.
pub const blur = @import("raster/blur.zig");
/// Thumbnails of pictures, kept as the freedesktop specification keeps them.
pub const thumbnails = @import("raster/thumbnails.zig");

test {
    _ = @import("raster/golden_test.zig");
}
