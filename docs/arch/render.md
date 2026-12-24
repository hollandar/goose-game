# `render` — architecture

Vulkan device/queues, swapchain, the frame graph and its passes
(shadow/opaque/sky/post/debug), materials, the pipeline cache and GPU
stats.

**Design (authoritative):** [DESIGN.md §9 — renderer
design](../../DESIGN.md), [§8 — shader pipeline](../../DESIGN.md),
[§6 — native layer](../../DESIGN.md).
**API:** [docs/api/render.md](../api/render.md)

## Key points

- **Graceful device layer**: `render::init(validation, device_pref) ->
  VkDevice` — failure comes back as `handle == 0` + `error` (also
  logged), never a trap; games check the handle. Device selection:
  substring override, else discrete → integrated → virtual → cpu.
- **Frames-in-flight pair** (§9, M0-T8): K = 2 slots, each an
  acquire/present semaphore pair + fence; `begin_frame` waits the slot's
  fence, `end_frame` submits/signals/presents. Everything rides the
  single graphics queue, keeping the binary semaphores' signal/consume
  pairing intact.
- **Out-of-date is routine**: `ERR_OUT_OF_DATE` (-7) anywhere in the
  cycle → `recreate(sc, w, h)`; teardown order swapchain → surface →
  device → instance.
- **Slang shaders** compile at build time with reflection (§8); the
  editor's hot-reload is the optional spike (§8.4).
- The editor draws **through** this frame graph — ImGui draw data becomes
  a pass after transparents (R-REN-12, R-EDIT-14).
- `render_bindings.goose` is generated (the binding tables); the API
  page's prose covers it instead of a rendered page section.
