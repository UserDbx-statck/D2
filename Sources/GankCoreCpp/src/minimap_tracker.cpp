#include "minimap_tracker.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace gank {

namespace {

bool is_finite_unit(float v) {
    return std::isfinite(v) && v >= 0.0f && v <= 1.0f;
}

float clamp01(float v) {
    if (!std::isfinite(v)) return 0.5f;
    return std::clamp(v, 0.0f, 1.0f);
}

// Bilinear resize RGBA template icon and apply an inner circular mask (radius 0.43)
// so Dota 2's colored team ring / directional arrow around minimap icons doesn't hurt matching.
TemplateIcon resize_template_icon(const TemplateIcon& src, int dst_w, int dst_h) {
    TemplateIcon dst;
    if (!src.valid() || dst_w < 8 || dst_h < 8 || dst_w > 64 || dst_h > 64) {
        return dst;
    }
    dst.width = dst_w;
    dst.height = dst_h;
    dst.rgba.resize(static_cast<size_t>(dst_w) * static_cast<size_t>(dst_h) * 4, 0);

    const float cx = 0.5f * static_cast<float>(dst_w - 1);
    const float cy = 0.5f * static_cast<float>(dst_h - 1);
    const float max_r2 = (0.43f * static_cast<float>(std::min(dst_w, dst_h))) *
                         (0.43f * static_cast<float>(std::min(dst_w, dst_h)));

    for (int y = 0; y < dst_h; ++y) {
        const float sy = (static_cast<float>(y) + 0.5f) * static_cast<float>(src.height) / static_cast<float>(dst_h) - 0.5f;
        const int y0 = std::clamp(static_cast<int>(std::floor(sy)), 0, src.height - 1);
        const int y1 = std::min(y0 + 1, src.height - 1);
        const float fy = std::clamp(sy - static_cast<float>(y0), 0.0f, 1.0f);

        for (int x = 0; x < dst_w; ++x) {
            const float dx = static_cast<float>(x) - cx;
            const float dy = static_cast<float>(y) - cy;
            const size_t di = (static_cast<size_t>(y) * static_cast<size_t>(dst_w) + static_cast<size_t>(x)) * 4;
            if (dx * dx + dy * dy > max_r2) {
                dst.rgba[di + 3] = 0;
                continue;
            }

            const float sx = (static_cast<float>(x) + 0.5f) * static_cast<float>(src.width) / static_cast<float>(dst_w) - 0.5f;
            const int x0 = std::clamp(static_cast<int>(std::floor(sx)), 0, src.width - 1);
            const int x1 = std::min(x0 + 1, src.width - 1);
            const float fx = std::clamp(sx - static_cast<float>(x0), 0.0f, 1.0f);

            const auto sample = [&](int px, int py, int c) -> float {
                return static_cast<float>(src.rgba[(static_cast<size_t>(py) * static_cast<size_t>(src.width) + static_cast<size_t>(px)) * 4 + static_cast<size_t>(c)]);
            };

            for (int c = 0; c < 4; ++c) {
                const float v00 = sample(x0, y0, c);
                const float v10 = sample(x1, y0, c);
                const float v01 = sample(x0, y1, c);
                const float v11 = sample(x1, y1, c);
                const float v0 = v00 + (v10 - v00) * fx;
                const float v1 = v01 + (v11 - v01) * fx;
                const float v = v0 + (v1 - v0) * fy;
                dst.rgba[di + static_cast<size_t>(c)] = static_cast<uint8_t>(std::clamp(std::lround(v), 0L, 255L));
            }
        }
    }
    return dst;
}

// Evaluate masked RGB normalized cross-correlation (returns [-1, 1]) at (ox, oy).
float eval_masked_ncc(
    const uint8_t* frame_rgba,
    int frame_stride,
    const TemplateIcon& tpl,
    int ox,
    int oy,
    int pixel_step
) {
    double sum_f = 0.0;
    double sum_t = 0.0;
    int count = 0;

    for (int ty = 0; ty < tpl.height; ty += pixel_step) {
        const uint8_t* f_row = frame_rgba + static_cast<size_t>(oy + ty) * static_cast<size_t>(frame_stride);
        const uint8_t* t_row = tpl.rgba.data() + static_cast<size_t>(ty) * static_cast<size_t>(tpl.width) * 4;
        for (int tx = 0; tx < tpl.width; tx += pixel_step) {
            const uint8_t* tp = t_row + static_cast<size_t>(tx) * 4;
            if (tp[3] <= 128) continue;
            const uint8_t* fp = f_row + static_cast<size_t>(ox + tx) * 4;
            // Luminance-weighted RGB sum
            double fv = 0.299 * fp[0] + 0.587 * fp[1] + 0.114 * fp[2];
            double tv = 0.299 * tp[0] + 0.587 * tp[1] + 0.114 * tp[2];
            sum_f += fv;
            sum_t += tv;
            ++count;
        }
    }

    if (count < 6) {
        return -1.0f;
    }

    const double mean_f = sum_f / static_cast<double>(count);
    const double mean_t = sum_t / static_cast<double>(count);

    double num = 0.0;
    double den_f = 0.0;
    double den_t = 0.0;
    double color_l1 = 0.0;

    for (int ty = 0; ty < tpl.height; ty += pixel_step) {
        const uint8_t* f_row = frame_rgba + static_cast<size_t>(oy + ty) * static_cast<size_t>(frame_stride);
        const uint8_t* t_row = tpl.rgba.data() + static_cast<size_t>(ty) * static_cast<size_t>(tpl.width) * 4;
        for (int tx = 0; tx < tpl.width; tx += pixel_step) {
            const uint8_t* tp = t_row + static_cast<size_t>(tx) * 4;
            if (tp[3] <= 128) continue;
            const uint8_t* fp = f_row + static_cast<size_t>(ox + tx) * 4;

            double fv = 0.299 * fp[0] + 0.587 * fp[1] + 0.114 * fp[2];
            double tv = 0.299 * tp[0] + 0.587 * tp[1] + 0.114 * tp[2];
            double df = fv - mean_f;
            double dt = tv - mean_t;
            num += df * dt;
            den_f += df * df;
            den_t += dt * dt;

            color_l1 += std::abs(static_cast<int>(fp[0]) - static_cast<int>(tp[0])) +
                        std::abs(static_cast<int>(fp[1]) - static_cast<int>(tp[1])) +
                        std::abs(static_cast<int>(fp[2]) - static_cast<int>(tp[2]));
        }
    }

    // Color similarity [0, 1] prevents grayscale-identical flat patches from false-matching.
    const double color_sim = 1.0 - (color_l1 / (static_cast<double>(count) * 3.0 * 255.0));

    if (den_f < 1e-6 || den_t < 1e-6) {
        return static_cast<float>(color_sim);
    }

    const double ncc = num / std::sqrt(den_f * den_t);
    const double combined = 0.65 * std::max(0.0, ncc) + 0.35 * std::max(0.0, color_sim);
    return static_cast<float>(combined);
}

} // namespace

MinimapTracker::MinimapTracker() {
    reset();
}

void MinimapTracker::reset() {
    for (auto& hero : enemies_) {
        hero.ever_seen = false;
        hero.visible_now = false;
        hero.is_dead = false;
        hero.confidence = 0.0f;
        hero.last_seen_x = 0.5f;
        hero.last_seen_y = 0.5f;
        hero.last_seen_clock = 0.0;
        hero.missing_seconds = 0.0;
        hero.velocity_x = 0.0f;
        hero.velocity_y = 0.0f;
    }
    local_seen_ = false;
    local_x_ = 0.5f;
    local_y_ = 0.5f;
}

void MinimapTracker::clear_enemies() {
    for (auto& hero : enemies_) {
        hero = TrackedHero{};
    }
}

bool MinimapTracker::register_enemy(
    int slot,
    const std::string& name,
    float threat_weight,
    const uint8_t* rgba,
    int width,
    int height
) {
    if (slot < 0 || slot >= GANK_MAX_ENEMIES || name.empty()) {
        return false;
    }
    if (!std::isfinite(threat_weight)) {
        return false;
    }

    TrackedHero& hero = enemies_[static_cast<size_t>(slot)];
    hero = TrackedHero{};
    hero.configured = true;
    hero.name = name.substr(0, GANK_NAME_CAP - 1);
    hero.threat_weight = std::clamp(threat_weight, 0.5f, 2.0f);

    if (rgba != nullptr && width >= 4 && height >= 4 && width <= 128 && height <= 128) {
        const size_t bytes = static_cast<size_t>(width) * static_cast<size_t>(height) * 4;
        hero.icon.width = width;
        hero.icon.height = height;
        hero.icon.rgba.assign(rgba, rgba + bytes);

        // Precompute 3 scales (0.75x, 1.0x, 1.35x) to automatically adapt to Dota 2's minimap hero icon size slider.
        hero.multi_scale_icons.clear();
        hero.multi_scale_icons.push_back(hero.icon);
        if (width >= 16 && height >= 16) {
            const float scales[2] = {0.75f, 1.35f};
            for (float s : scales) {
                int sw = static_cast<int>(std::lround(static_cast<float>(width) * s));
                int sh = static_cast<int>(std::lround(static_cast<float>(height) * s));
                if (sw >= 12 && sw <= 48 && sw != width) {
                    TemplateIcon scaled = resize_template_icon(hero.icon, sw, sh);
                    if (scaled.valid()) {
                        hero.multi_scale_icons.push_back(std::move(scaled));
                    }
                }
            }
        }
    }
    return true;
}

bool MinimapTracker::register_local_template(const uint8_t* rgba, int width, int height) {
    if (rgba == nullptr || width < 4 || height < 4 || width > 128 || height > 128) {
        return false;
    }
    const size_t bytes = static_cast<size_t>(width) * static_cast<size_t>(height) * 4;
    local_icon_.width = width;
    local_icon_.height = height;
    local_icon_.rgba.assign(rgba, rgba + bytes);
    return true;
}

MatchResult MinimapTracker::find_template(
    const uint8_t* frame_rgba,
    int frame_w,
    int frame_h,
    int stride_bytes,
    const TemplateIcon& tpl,
    float threshold
) const {
    MatchResult best;
    if (!tpl.valid() || frame_w < tpl.width || frame_h < tpl.height) {
        return best;
    }

    const int max_x = frame_w - tpl.width;
    const int max_y = frame_h - tpl.height;
    const int coarse_step = (frame_w >= 160 && frame_h >= 160) ? 2 : 1;
    const int tpl_coarse_step = (tpl.width >= 16 && tpl.height >= 16) ? 2 : 1;

    int best_x = 0;
    int best_y = 0;
    float best_coarse = -1.0f;

    for (int y = 0; y <= max_y; y += coarse_step) {
        for (int x = 0; x <= max_x; x += coarse_step) {
            const float s = eval_masked_ncc(frame_rgba, stride_bytes, tpl, x, y, tpl_coarse_step);
            if (s > best_coarse) {
                best_coarse = s;
                best_x = x;
                best_y = y;
            }
        }
    }

    // Fine 5x5 refinement around coarse peak with full pixel density.
    float best_fine = -1.0f;
    int fine_x = best_x;
    int fine_y = best_y;
    const int rx0 = std::max(0, best_x - 2);
    const int rx1 = std::min(max_x, best_x + 2);
    const int ry0 = std::max(0, best_y - 2);
    const int ry1 = std::min(max_y, best_y + 2);

    for (int y = ry0; y <= ry1; ++y) {
        for (int x = rx0; x <= rx1; ++x) {
            const float s = eval_masked_ncc(frame_rgba, stride_bytes, tpl, x, y, 1);
            if (s > best_fine) {
                best_fine = s;
                fine_x = x;
                fine_y = y;
            }
        }
    }

    if (best_fine >= threshold) {
        best.found = true;
        best.score = best_fine;
        best.norm_x = clamp01((static_cast<float>(fine_x) + 0.5f * static_cast<float>(tpl.width)) /
                              static_cast<float>(frame_w));
        best.norm_y = clamp01((static_cast<float>(fine_y) + 0.5f * static_cast<float>(tpl.height)) /
                              static_cast<float>(frame_h));
    }
    return best;
}

void MinimapTracker::update_enemy_state(
    TrackedHero& hero,
    bool visible,
    float norm_x,
    float norm_y,
    float confidence,
    double clock_time,
    bool paused
) {
    if (!std::isfinite(clock_time)) return;

    if (visible && is_finite_unit(norm_x) && is_finite_unit(norm_y)) {
        if (hero.ever_seen && !paused && !hero.is_dead) {
            const double dt = clock_time - hero.last_seen_clock;
            if (dt > 0.05 && dt < 10.0) {
                const float raw_vx = static_cast<float>((norm_x - hero.last_seen_x) / dt);
                const float raw_vy = static_cast<float>((norm_y - hero.last_seen_y) / dt);
                // Exponential smoothing to avoid jitter from 1-2px template shifts
                hero.velocity_x = 0.6f * raw_vx + 0.4f * hero.velocity_x;
                hero.velocity_y = 0.6f * raw_vy + 0.4f * hero.velocity_y;
            }
        }
        hero.is_dead = false;
        hero.ever_seen = true;
        hero.visible_now = true;
        hero.confidence = std::clamp(std::isfinite(confidence) ? confidence : 0.0f, 0.0f, 1.0f);
        hero.last_seen_x = norm_x;
        hero.last_seen_y = norm_y;
        hero.last_seen_clock = clock_time;
        hero.missing_seconds = 0.0;
    } else {
        hero.visible_now = false;
        hero.confidence = 0.0f;
        if (hero.is_dead) {
            hero.missing_seconds = 0.0;
        } else if (hero.ever_seen && !paused) {
            const double delta = clock_time - hero.last_seen_clock;
            hero.missing_seconds = (delta > 0.0) ? delta : 0.0;
        }
    }
}

bool MinimapTracker::process_frame_rgba(
    const uint8_t* rgba,
    int width,
    int height,
    int stride_bytes,
    double clock_time,
    bool paused,
    float threshold
) {
    if (rgba == nullptr || width < 16 || height < 16 || width > 2048 || height > 2048) {
        return false;
    }
    if (stride_bytes < width * 4 || !std::isfinite(clock_time) || !std::isfinite(threshold)) {
        return false;
    }

    const float clamped_thresh = std::clamp(threshold, 0.30f, 0.99f);

    if (local_icon_.valid()) {
        MatchResult loc = find_template(rgba, width, height, stride_bytes, local_icon_, clamped_thresh);
        if (loc.found) {
            local_seen_ = true;
            local_x_ = loc.norm_x;
            local_y_ = loc.norm_y;
        }
    }

    for (auto& hero : enemies_) {
        if (!hero.configured || !hero.icon.valid()) continue;
        MatchResult best;
        if (hero.multi_scale_icons.empty()) {
            best = find_template(rgba, width, height, stride_bytes, hero.icon, clamped_thresh);
        } else {
            for (const auto& tpl : hero.multi_scale_icons) {
                MatchResult cand = find_template(rgba, width, height, stride_bytes, tpl, clamped_thresh);
                if (cand.found && (!best.found || cand.score > best.score)) {
                    best = cand;
                }
            }
        }
        update_enemy_state(hero, best.found, best.norm_x, best.norm_y, best.score, clock_time, paused);
    }

    return true;
}

bool MinimapTracker::observe_enemy(
    int slot,
    bool visible,
    float norm_x,
    float norm_y,
    float confidence,
    double clock_time,
    bool paused
) {
    if (slot < 0 || slot >= GANK_MAX_ENEMIES) {
        return false;
    }
    TrackedHero& hero = enemies_[static_cast<size_t>(slot)];
    if (!hero.configured) {
        return false;
    }
    update_enemy_state(hero, visible, norm_x, norm_y, confidence, clock_time, paused);
    return true;
}

bool MinimapTracker::set_enemy_alive(
    int slot,
    bool alive,
    bool team_is_radiant,
    double clock_time
) {
    if (slot < 0 || slot >= GANK_MAX_ENEMIES || !std::isfinite(clock_time)) {
        return false;
    }
    TrackedHero& hero = enemies_[static_cast<size_t>(slot)];
    if (!hero.configured) {
        return false;
    }

    if (!alive) {
        hero.is_dead = true;
        hero.visible_now = false;
        hero.confidence = 0.0f;
        hero.missing_seconds = 0.0;
        hero.velocity_x = 0.0f;
        hero.velocity_y = 0.0f;
    } else if (hero.is_dead) {
        // Respawn transition: enemy spawns in their own fountain.
        hero.is_dead = false;
        hero.ever_seen = true;
        hero.visible_now = false;
        hero.last_seen_x = team_is_radiant ? 0.88f : 0.12f;
        hero.last_seen_y = team_is_radiant ? 0.12f : 0.88f;
        hero.last_seen_clock = clock_time;
        hero.missing_seconds = 0.0;
        hero.velocity_x = 0.0f;
        hero.velocity_y = 0.0f;
    }
    return true;
}

// Coordinate convention: normalized [0, 1] x [0, 1], origin top-left.
// Radiant Base is bottom-left (x < 0.26, y > 0.74); Dire Base is top-right (x > 0.74, y < 0.26).
std::string MinimapTracker::classify_zone(float norm_x, float norm_y) {
    const float x = clamp01(norm_x);
    const float y = clamp01(norm_y);

    if (x < 0.25f && y > 0.75f) return "Radiant Base";
    if (x > 0.75f && y < 0.25f) return "Dire Base";

    // Corner Twin Gates / Roshan Pits (Dota 7.33+ corners)
    if (x < 0.16f && y < 0.16f) return "Top-Left Corner / Roshan Pit";
    if (x > 0.84f && y > 0.84f) return "Bot-Right Corner / Roshan Pit";

    // Mid lane diagonal: x + y ~= 1.0
    const float diag_dist = std::abs((x + y) - 1.0f);
    if (diag_dist < 0.11f) {
        if (x < 0.42f) return "Radiant Mid Lane";
        if (x > 0.58f) return "Dire Mid Lane";
        return "Mid River";
    }

    // River diagonal: y - x ~= 0.0 (from top-left to bot-right)
    const float river_dist = std::abs(y - x);
    if (river_dist < 0.09f && x > 0.22f && x < 0.78f) {
        return (x < 0.50f) ? "Top River / Rune" : "Bot River / Rune";
    }

    // Side lanes
    if (x < 0.16f || y < 0.16f) return "Top Lane";
    if (x > 0.84f || y > 0.84f) return "Bot Lane";

    // Jungles / Triangle
    if (x + y > 1.0f) {
        return (x < 0.50f) ? "Radiant Triangle / Safe Jungle" : "Radiant Bot Jungle";
    } else {
        return (x < 0.50f) ? "Dire Top Jungle" : "Dire Triangle / Safe Jungle";
    }
}

} // namespace gank
