#include "gank_core.h"

#include <algorithm>
#include <cstring>
#include <new>
#include <string>

#include "minimap_tracker.hpp"
#include "risk_engine.hpp"

struct GankEngine {
    gank::MinimapTracker tracker;
    gank::RiskEngine risk;
};

extern "C" {

GankEngine* gank_engine_create(void) {
    return new (std::nothrow) GankEngine();
}

void gank_engine_destroy(GankEngine* engine) {
    delete engine;
}

void gank_engine_reset(GankEngine* engine) {
    if (!engine) return;
    engine->tracker.reset();
    engine->risk.reset();
}

void gank_engine_clear_enemies(GankEngine* engine) {
    if (!engine) return;
    engine->tracker.clear_enemies();
    engine->risk.reset();
}

bool gank_engine_register_enemy(
    GankEngine* engine,
    int32_t slot,
    const char* hero_name,
    float threat_weight,
    const uint8_t* rgba_data,
    int32_t width,
    int32_t height
) {
    if (!engine || !hero_name) return false;
    return engine->tracker.register_enemy(
        slot,
        std::string(hero_name),
        threat_weight,
        rgba_data,
        width,
        height
    );
}

bool gank_engine_register_local_template(
    GankEngine* engine,
    const uint8_t* rgba_data,
    int32_t width,
    int32_t height
) {
    if (!engine) return false;
    return engine->tracker.register_local_template(rgba_data, width, height);
}

bool gank_engine_process_minimap_rgba(
    GankEngine* engine,
    const uint8_t* rgba_data,
    int32_t width,
    int32_t height,
    int32_t stride_bytes,
    double clock_time,
    bool paused,
    float match_threshold
) {
    if (!engine) return false;
    return engine->tracker.process_frame_rgba(
        rgba_data,
        width,
        height,
        stride_bytes,
        clock_time,
        paused,
        match_threshold
    );
}

bool gank_engine_observe_enemy(
    GankEngine* engine,
    int32_t slot,
    bool visible,
    float norm_x,
    float norm_y,
    float confidence,
    double clock_time,
    bool paused
) {
    if (!engine) return false;
    return engine->tracker.observe_enemy(
        slot,
        visible,
        norm_x,
        norm_y,
        confidence,
        clock_time,
        paused
    );
}

bool gank_engine_set_enemy_alive(
    GankEngine* engine,
    int32_t slot,
    bool alive,
    bool team_is_radiant,
    double clock_time
) {
    if (!engine) return false;
    return engine->tracker.set_enemy_alive(slot, alive, team_is_radiant, clock_time);
}

bool gank_engine_evaluate(
    GankEngine* engine,
    const GankMatchSnapshot* snapshot,
    double ai_cooldown_seconds,
    GankAssessment* out_assessment
) {
    if (!engine || !snapshot || !out_assessment) return false;
    return engine->risk.evaluate(engine->tracker, *snapshot, ai_cooldown_seconds, *out_assessment);
}

void gank_engine_mark_ai_dispatched(GankEngine* engine, double clock_time) {
    if (!engine) return;
    engine->risk.mark_ai_dispatched(clock_time);
}

void gank_classify_minimap_zone(float norm_x, float norm_y, char* out_buf, size_t out_cap) {
    if (!out_buf || out_cap == 0) return;
    const std::string zone = gank::MinimapTracker::classify_zone(norm_x, norm_y);
    const size_t n = std::min(out_cap - 1, zone.size());
    std::memcpy(out_buf, zone.data(), n);
    out_buf[n] = '\0';
}

} // extern "C"
