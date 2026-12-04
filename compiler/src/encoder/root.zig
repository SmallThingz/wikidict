const blobs = @import("blob_encoder");

pub const part_kind = blobs.part_kind;
pub const language_source = @import("language_source.zig");
pub const document_ir = blobs.document_ir;
pub const wikitext_syntax = blobs.wikitext_syntax;
pub const blob_format = blobs.blob_format;
pub const blob_catalog = blobs.blob_catalog;
pub const alias_codec = blobs.alias_codec;
pub const redirect_source = @import("redirect_source.zig");
pub const page_redirects = @import("namespace_registry").page_redirects;
pub const namespace_coverage = blobs.namespace_coverage;
pub const presentation_types = blobs.presentation_types;
pub const presentation_image_map = @import("presentation_image_map.zig");
pub const presentation_codec = blobs.presentation_codec;
pub const table_style_profile = @import("table_style_profile.zig");
pub const blob_files = @import("blob_files");
pub const blob_builder = @import("blob_builder.zig");
pub const presentation_compile = @import("presentation_compile.zig");
pub const presentation_citations = @import("presentation_citations.zig");
pub const presentation_layout = @import("presentation_layout.zig");
pub const presentation_document = @import("presentation_document.zig");

test "encoder root imports bundle-time presentation modules" {
    _ = part_kind;
    _ = language_source;
    _ = document_ir;
    _ = blob_format;
    _ = blob_catalog;
    _ = redirect_source;
    _ = page_redirects;
    _ = presentation_types;
    _ = presentation_image_map;
    _ = presentation_codec;
    _ = table_style_profile;
    _ = blob_files;
    _ = blob_builder;
    _ = presentation_compile;
    _ = presentation_citations;
    _ = presentation_layout;
    _ = presentation_document;
    _ = @import("presentation_heading_anchors.zig");
    _ = @import("manx_heading_roles.zig");
}
