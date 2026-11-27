#ifndef GANK_CORE_H
#define GANK_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define GANK_MAX_ENEMIES 5
#define GANK_NAME_CAP 64
#define GANK_ZONE_CAP 64

typedef enum {
    GANK_RISK_LOW = 0,
    GANK_RISK_MEDIUM = 1,
    GANK_RISK_HIGH = 2,
    GANK_RISK_CRITICAL = 3
} GankRiskLevel;

typedef struct {
    double clock_time;
    bool paused;
    bool daytime;
    bool nightstalker_night;
    bool team_is_radiant;
    bool local_hero_alive;
    float local_hp_percent;       // [0.0, 1.0]
    float local_mana_percent;     // [0.0, 1.0]
    int32_t local_level;
    bool has_tp_ready;
    bool has_bkb_ready;
    bool has_escape_ready;
    bool has_local_pos;
    float local_pos_x;            // normalized [0, 1], origin top-left
    float local_pos_y;            // normalized [0, 1], origin top-left
} GankMatchSnapshot;

typedef struct {
    char hero_name[GANK_NAME_CAP];
    bool ever_seen;
    bool visible_now;
    bool is_dead;
    bool has_template;
    float confidence;
    float last_seen_x;            // normalized [0, 1], origin top-left
    float last_seen_y;            // normalized [0, 1], origin top-left
    double last_seen_clock;
    double missing_seconds;
    float velocity_x;             // normalized units per second
    float velocity_y;
    float threat_weight;          // [0.5, 2.0], default 1.0
    float estimated_travel_sec;   // -1 if unknown
    float individual_risk;        // [0, 100]
    char last_seen_zone[GANK_ZONE_CAP];
} GankEnemyReport;

typedef struct {
    float gank_risk_score;        // [0, 100]
    float farm_risk_score;        // [0, 100]
    float lane_exposure;          // [0, 1], 0 = near own base/tower, 1 = deep enemy side
    GankRiskLevel risk_level;
    int32_t missing_enemy_count;
    int32_t tracked_enemy_count;
    bool should_trigger_ai;
    float local_pos_x;
    float local_pos_y;
    char local_zone[GANK_ZONE_CAP];
    GankEnemyReport enemies[GANK_MAX_ENEMIES];
} GankAssessment;

typedef struct GankEngine GankEngine;

GankEngine* gank_engine_create(void);
void gank_engine_destroy(GankEngine* engine);
void gank_engine_reset(GankEngine* engine);
void gank_engine_clear_enemies(GankEngine* engine);

// Register an enemy hero slot (0..4) with optional RGBA8888 template icon.
// If rgba_data is NULL or width/height == 0, the hero can still be updated manually.
bool gank_engine_register_enemy(
    GankEngine* engine,
    int32_t slot,
    const char* hero_name,
    float threat_weight,
    const uint8_t* rgba_data,
    int32_t width,
    int32_t height
);

// Register local hero RGBA8888 template icon for minimap self-localization.
bool gank_engine_register_local_template(
    GankEngine* engine,
    const uint8_t* rgba_data,
    int32_t width,
    int32_t height
);

// Process a minimap RGBA8888 frame and update tracked hero positions.
// stride_bytes must be >= width * 4.
bool gank_engine_process_minimap_rgba(
    GankEngine* engine,
    const uint8_t* rgba_data,
    int32_t width,
    int32_t height,
    int32_t stride_bytes,
    double clock_time,
    bool paused,
    float match_threshold
);

// Manual/simulated observation injection for a specific enemy slot (useful for tests/replays).
bool gank_engine_observe_enemy(
    GankEngine* engine,
    int32_t slot,
    bool visible,
    float norm_x,
    float norm_y,
    float confidence,
    double clock_time,
    bool paused
);

// Update an enemy hero's alive/dead state (e.g., from top-bar grayscale detection).
// Dead enemies are excluded from gank risk; respawning resets last_seen to enemy base.
bool gank_engine_set_enemy_alive(
    GankEngine* engine,
    int32_t slot,
    bool alive,
    bool team_is_radiant,
    double clock_time
);

// Evaluate current gank and farm risk from GSI snapshot + tracked minimap state.
bool gank_engine_evaluate(
    GankEngine* engine,
    const GankMatchSnapshot* snapshot,
    double ai_cooldown_seconds,
    GankAssessment* out_assessment
);

// Mark that an AI call was dispatched at the given clock_time to update cooldown hysteresis.
void gank_engine_mark_ai_dispatched(GankEngine* engine, double clock_time);

// Pure helper: classify normalized minimap coordinates (0..1, top-left origin) into a zone name.
void gank_classify_minimap_zone(float norm_x, float norm_y, char* out_buf, size_t out_cap);

#ifdef __cplusplus
}
#endif

#endif // GANK_CORE_H
