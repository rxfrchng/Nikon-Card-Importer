# MetadataInfrastructure

ExifTool process integration and normalized Nikon MakerNote metadata belong here. The bundled configuration owns model-specific FlashInfo 0301 corrections, including Z8/Z6III/Z50II camera-side flash compensation, while the Swift adapter falls back to ExifTool's legacy `FlashExposureComp` tag for older records.
