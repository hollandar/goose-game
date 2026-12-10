// Vulkan device shim test (M0-T6, PLAN.md test criteria):
//   * device init succeeds where a device exists (lavapipe on CI) and
//     returns a non-empty name + queue family info;
//   * the simulated no-ICD path (VK_TEST_MODE=no_icd, with
//     VK_ICD_FILENAMES forced to a nonexistent path by ctest) fails
//     gracefully — failure at instance or device level, with a message;
//   * everywhere else (no loader linked, loader without ICD) the graceful
//     skip paths are exercised and must exit 0.
//
// Registered unconditionally (the shim builds everywhere); the hard
// assertions only run when a physical device is actually present.
#include "check.h"
#include "eng_vk.h"

#include <stdio.h>
#include <string.h>

// Build an EngStr (the { data, len } slice Goose's `const u8[:]` arrives
// as) from a C string literal — same helper shape as test_window.c.
static EngStr engstr(const char* s) {
    EngStr r;
    r.data = s;
    r.len = (int64_t)strlen(s);
    return r;
}

int main(void) {
    const char* mode = getenv("VK_TEST_MODE");
    int no_icd = mode && strcmp(mode, "no_icd") == 0;

    // --- no-ICD simulation: graceful failure with a message, wherever it
    // fails (instance or device level — loader behavior varies). -------------
    if (no_icd) {
        uint64_t inst = eng_vk_instance_create(0);
        uint64_t dev = inst != 0 ? eng_vk_device_create(inst, engstr("")) : 0;
        CHECK(inst == 0 || dev == 0);              // must fail somewhere
        CHECK(strlen(eng_last_error()) > 0);       // ...with a message
        printf("no-ICD graceful: inst=%llu dev=%llu msg=\"%s\"\n",
               (unsigned long long)inst, (unsigned long long)dev,
               eng_last_error());
        if (dev != 0) eng_vk_device_destroy(dev);
        if (inst != 0) eng_vk_instance_destroy(inst);
        return 0;
    }

    // --- normal mode ---------------------------------------------------------
    // validation=1 also exercises the graceful "layer absent" path (CI
    // images may not ship the validation layers).
    uint64_t inst = eng_vk_instance_create(1);
    if (inst == 0) {
        CHECK(strlen(eng_last_error()) > 0);
        printf("skip: no Vulkan instance (%s)\n", eng_last_error());
        return 0; // loader-less dev machine: graceful path is the test
    }

    int32_t phys = eng_vk_physical_count(inst);
    CHECK(phys >= 0);
    if (phys == 0) {
        printf("skip: no Vulkan ICD (instance ok, 0 physical devices)\n");
        eng_vk_instance_destroy(inst);
        return 0;
    }

    uint64_t dev = eng_vk_device_create(inst, engstr(""));
    CHECK(dev != 0); // a device IS present (lavapipe on CI) — must come up

    // Non-empty device name (task criterion).
    uint8_t name[256];
    EngU8Slice name_out = { name, 256 };
    int64_t nlen = eng_vk_device_name(dev, name_out);
    CHECK(nlen > 0);
    size_t cap = nlen < 255 ? (size_t)nlen : 255u;
    name[cap] = '\0';
    printf("device: %s\n", (char*)name);

    // Flat info: queue families present, family count sane.
    EngVkDeviceInfo info;
    memset(&info, 0, sizeof(info));
    CHECK(eng_vk_device_info(dev, &info) == ENG_OK);
    CHECK(info.graphics_family >= 0);
    CHECK(info.queue_family_count > 0);
    printf("api=%u vendor=%04x device=%04x type=%u gfx=%d compute=%d families=%d\n",
           info.api_version, info.vendor_id, info.device_id, info.device_type,
           info.graphics_family, info.compute_family, info.queue_family_count);

    // Validation messenger: error count is queryable (clean init = 0).
    int32_t verr = eng_vk_validation_errors(inst);
    CHECK(verr >= 0);
    printf("validation errors: %d\n", verr);

    // Bad handles are errors, not crashes.
    CHECK(eng_vk_device_create(9999, engstr("")) == 0);
    CHECK(eng_vk_physical_count(9999) == ENG_ERR_BAD_ARG);
    CHECK(eng_vk_device_info(0, &info) == ENG_ERR_BAD_ARG);
    CHECK(eng_vk_device_name(9999, name_out) == 0);
    CHECK(eng_vk_validation_errors(9999) == ENG_ERR_BAD_ARG);

    // Device preference override: a name matching nothing fails with a
    // message naming the preference (the Goose test asserts this branch).
    CHECK(eng_vk_device_create(inst, engstr("no-such-device-9f3k")) == 0);
    CHECK(strstr(eng_last_error(), "no-such-device-9f3k") != NULL);

    // Clean teardown; double-destroy is a safe no-op.
    eng_vk_device_destroy(dev);
    eng_vk_device_destroy(dev);
    eng_vk_instance_destroy(inst);
    eng_vk_instance_destroy(inst);
    printf("vk ok\n");
    return 0;
}
