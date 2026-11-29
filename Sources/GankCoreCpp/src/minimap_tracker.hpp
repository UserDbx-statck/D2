#ifndef GANK_MINIMAP_TRACKER_HPP
#define GANK_MINIMAP_TRACKER_HPP

#include <array>
#include <cstdint>
#include <string>
#include <vector>

#include "gank_core.h"

namespace gank {

struct MaskedPixel {
    int16_t x;
    int16_t y;
    uint8_t r;
    uint8_t g;
    uint8_t b;
    float lum;
};

struct TemplateIcon {
    int width = 0;
    int height = 0;
    std::vector<uint8_t> rgba;
    // Precomputed masked pixel lists for 1-pass fast NCC (coarse step 2 & full step 1)
    std::vector<MaskedPixel> fine_pixels;
    std::vector<MaskedPixel> coarse_pixels;
    double fine_mean_t = 0.0;
    double fine_var_t = 0.0;
    double coarse_mean_t = 0.0;
    double coarse_var_t = 0.0;

    bool valid() const {
        return width >= 4 && height >= 4 &&
               rgba.size() == static_cast<size_t>(width) * static_cast<size_t>(height) * 4;
    }

    void precompute();
};

struct MatchResult {
    bool found = false;
    float norm_x = 0.0f;
    float norm_y = 0.0f;
    float score = 0.0f;
};

struct TrackedHero {
    bool configured = false;
    std::string name;
    float threat_weight = 1.0f;
    TemplateIcon icon;
    std::vector<TemplateIcon> multi_scale_icons;

    bool ever_seen = false;
    bool visible_now = false;
    bool is_dead = false;
    float confidence = 0.0f;
    float last_seen_x = 0.5f;
    float last_seen_y = 0.5f;
    double last_seen_clock = 0.0;
    double missing_seconds = 0.0;
    float velocity_x = 0.0f;
    float velocity_y = 0.0f;
};

class MinimapTracker {
public:
    MinimapTracker();

    void reset();
    void clear_enemies();

    bool register_enemy(
        int slot,
        const std::string& name,
        float threat_weight,
        const uint8_t* rgba,
        int width,
        int height
    );

    bool register_local_template(const uint8_t* rgba, int width, int height);

    bool process_frame_rgba(
        const uint8_t* rgba,
        int width,
        int height,
        int stride_bytes,
        double clock_time,
        bool paused,
        float threshold
    );

    bool observe_enemy(
        int slot,
        bool visible,
        float norm_x,
        float norm_y,
        float confidence,
        double clock_time,
        bool paused
    );

    bool set_enemy_alive(
        int slot,
        bool alive,
        bool team_is_radiant,
        double clock_time
    );

    const std::array<TrackedHero, GANK_MAX_ENEMIES>& enemies() const { return enemies_; }

    bool has_local_visual_pos() const { return local_seen_; }
    float local_visual_x() const { return local_x_; }
    float local_visual_y() const { return local_y_; }

    static std::string classify_zone(float norm_x, float norm_y);

private:
    MatchResult find_template(
        const uint8_t* frame_rgba,
        int frame_w,
        int frame_h,
        int stride_bytes,
        const TemplateIcon& tpl,
        float threshold
    ) const;

    void update_enemy_state(
        TrackedHero& hero,
        bool visible,
        float norm_x,
        float norm_y,
        float confidence,
        double clock_time,
        bool paused
    );

    std::array<TrackedHero, GANK_MAX_ENEMIES> enemies_;
    TemplateIcon local_icon_;
    bool local_seen_ = false;
    float local_x_ = 0.5f;
    float local_y_ = 0.5f;
    // Auto-locked scale index across all 5 enemies (0, 1, or 2; -1 = unlocked)
    int locked_scale_idx_ = -1;
    uint64_t frame_counter_ = 0;
};

} // namespace gank

#endif // GANK_MINIMAP_TRACKER_HPP
