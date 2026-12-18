(mount Std)
(mount McpSdk)

(add
  (module ConformanceTools
    (doc "Opt-in July MCP conformance fixture tools for standard text, media, embedded resource, mixed, and error responses.")

    ; Minimal 1-sample silent 16-bit mono 8 kHz PCM WAV (46 bytes).
    (let wav "UklGRiYAAABXQVZFZm10IBAAAAABAAEAQB8AAIA+AAACABAAZGF0YQIAAAAAAA==")

    (fn tools () (returns (at (global) (Std.Array McpSdk.BlockTools.Tool))) (effects) (errors)
      [(McpSdk.BlockTools.Tool
         .name "test_simple_text"
         .description "Return a simple text response for testing"
         .content [(McpSdk.Prompts.text_content "This is a simple text response for testing.")])
       (McpSdk.BlockTools.Tool
         .name "test_image_content"
         .description "Return a 1x1 PNG image response for testing"
         .content [(McpSdk.Prompts.image_content (~data Catalog.png) (~mime_type "image/png"))])
       (McpSdk.BlockTools.Tool
         .name "test_audio_content"
         .description "Return a minimal WAV audio response for testing"
         .content [(McpSdk.Sampling.audio_block (~data wav) (~mime_type "audio/wav"))])
       (McpSdk.BlockTools.Tool
         .name "test_embedded_resource"
         .description "Return an embedded text resource response for testing"
         .content [(McpSdk.Prompts.embedded_text_resource
                     (~uri "test://embedded-resource")
                     (~mime_type "text/plain")
                     (~text "This is an embedded resource content."))])
       (McpSdk.BlockTools.Tool
         .name "test_multiple_content_types"
         .description "Return text, image, and embedded resource content together"
         .content [(McpSdk.Prompts.text_content "Multiple content types test:")
                   (McpSdk.Prompts.image_content (~data Catalog.png) (~mime_type "image/png"))
                   (McpSdk.Prompts.embedded_text_resource
                     (~uri "test://mixed-content-resource")
                     (~mime_type "application/json")
                     (~text "{\"test\":\"data\",\"value\":123}"))])
       (McpSdk.BlockTools.Tool
         .name "test_error_handling"
         .description "Always return a tool-level error response for testing"
         .content [(McpSdk.Prompts.text_content "This tool intentionally returns an error for testing")]
         .is_error true)])))
