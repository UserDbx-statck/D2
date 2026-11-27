#include "risk_engine.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace gank {

namespace {

void copy_cstr(char* dst, size_t cap, const std::string& src) {
    if (cap == 0) return;
    const size_t n = std::min(cap - 1, src.size());
    std::memcpy(dst, src.data(), n);
    dst[n] = '\0';
}

float clamp_float(float v, float lo, float hi) {
    if (!std::isfinite(v)) return lo;
    return std::clamp(v, lo, hi);
}

} // namespace

void RiskEngine::reset() {
    has_dispatched_ai_ = false;
    last_ai_clock_ = -1e9;
    last_risk_level_ = GANK_RISK_LOW;
}

void RiskEngine::mark_ai_dispatched(double clock_time) {
    if (!std::isfinite(clock_time)) return;
    has_dispatched_ai_ = true;
    last_ai_clock_ = clock_time;
}

// Heuristic exposure [0, 1] based on progress from own base toward enemy base.
// Uncalibrated geometric baseline; refine once tower destruction state is integrated.
float RiskEngine::compute_lane_exposure(float x, float y, bool team_is_radiant) {
    // Own base anchor: Radiant (0.12, 0.88), Dire (0.88, 0.12)
    const float base_x = team_is_radiant ? 0.12f : 0.88f;
    const float base_y = team_is_radiant ? 0.88f : 0.12f;
    const float dx = x - base_x;
    const float dy = y - base_y;
    const float dist = std::sqrt(dx * dx + dy * dy);
    // Max diagonal across playable map is ~1.08
    return clamp_float(dist / 0.95f, 0.0f, 1.0f);
}

// Heuristic travel time across normalized minimap coordinates.
// Uncalibrated default: full map width (~16000 Dota units) at ~360-400 MS takes ~40-44 seconds.
float RiskEngine::estimate_travel_seconds(float dx, float dy, double clock_time) {
    const float dist = std::sqrt(dx * dx + dy * dy);
    const float map_seconds_per_unit = (clock_time > 900.0) ? 36.0f : 42.0f;
    return dist * map_seconds_per_unit;
}

bool RiskEngine::evaluate(
    const MinimapTracker& tracker,
    const GankMatchSnapshot& snapshot,
    double ai_cooldown_seconds,
    GankAssessment& out
) {
    std::memset(&out, 0, sizeof(out));

    if (!std::isfinite(snapshot.clock_time) || !std::isfinite(ai_cooldown_seconds)) {
        return false;
    }

    // Determine local hero position: explicit snapshot override > minimap tracker > center fallback.
    float local_x = 0.5f;
    float local_y = 0.5f;
    if (snapshot.has_local_pos &&
        std::isfinite(snapshot.local_pos_x) && std::isfinite(snapshot.local_pos_y)) {
        local_x = clamp_float(snapshot.local_pos_x, 0.0f, 1.0f);
        local_y = clamp_float(snapshot.local_pos_y, 0.0f, 1.0f);
    } else if (tracker.has_local_visual_pos()) {
        local_x = tracker.local_visual_x();
        local_y = tracker.local_visual_y();
    }

    out.local_pos_x = local_x;
    out.local_pos_y = local_y;
    copy_cstr(out.local_zone, GANK_ZONE_CAP, MinimapTracker::classify_zone(local_x, local_y));

    const float exposure = compute_lane_exposure(local_x, local_y, snapshot.team_is_radiant);
    out.lane_exposure = exposure;

    const auto& enemies = tracker.enemies();
    int32_t tracked_count = 0;
    int32_t missing_count = 0;
    int32_t active_missing_count = 0;
    int32_t visible_close_count = 0;
    float total_enemy_pressure = 0.0f;

    for (int i = 0; i < GANK_MAX_ENEMIES; ++i) {
        const TrackedHero& h = enemies[static_cast<size_t>(i)];
        GankEnemyReport& rep = out.enemies[i];
        if (!h.configured) continue;

        ++tracked_count;
        copy_cstr(rep.hero_name, GANK_NAME_CAP, h.name);
        rep.ever_seen = h.ever_seen;
        rep.visible_now = h.visible_now;
        rep.is_dead = h.is_dead;
        rep.has_template = h.icon.valid();
        rep.confidence = h.confidence;
        rep.last_seen_x = h.last_seen_x;
        rep.last_seen_y = h.last_seen_y;
        rep.last_seen_clock = h.last_seen_clock;
        rep.missing_seconds = h.missing_seconds;
        rep.velocity_x = h.velocity_x;
        rep.velocity_y = h.velocity_y;
        rep.threat_weight = h.threat_weight;
        rep.estimated_travel_sec = -1.0f;

        if (h.is_dead) {
            rep.individual_risk = 0.0f;
            copy_cstr(rep.last_seen_zone, GANK_ZONE_CAP, "Dead / Respawning");
            continue;
        }

        if (!h.icon.valid() && !h.ever_seen) {
            // Untrackable (no template PNG and no manual/GSI observation): do not fabricate missing threat.
            rep.individual_risk = 0.0f;
            copy_cstr(rep.last_seen_zone, GANK_ZONE_CAP, "No Template");
            continue;
        }

        copy_cstr(rep.last_seen_zone, GANK_ZONE_CAP,
                  h.ever_seen ? MinimapTracker::classify_zone(h.last_seen_x, h.last_seen_y) : "Unknown");

        if (!h.ever_seen) {
            // Never seen yet during active game -> mild baseline uncertainty after horn
            if (snapshot.clock_time > 20.0) {
                ++missing_count;
                rep.individual_risk = 4.0f * h.threat_weight;
                total_enemy_pressure += rep.individual_risk;
            }
            continue;
        }

        const float dx = local_x - h.last_seen_x;
        const float dy = local_y - h.last_seen_y;
        const float travel_sec = estimate_travel_seconds(dx, dy, snapshot.clock_time);
        rep.estimated_travel_sec = travel_sec;

        if (h.visible_now) {
            // Visible enemy is an immediate threat when close (< 8s travel).
            if (travel_sec < 8.0f) {
                const float raw_vis = clamp_float((8.0f - travel_sec) * 3.5f * h.threat_weight, 0.0f, 35.0f);
                rep.individual_risk = raw_vis;
                if (raw_vis >= 10.0f) {
                    ++visible_close_count;
                    total_enemy_pressure += raw_vis * 0.90f;
                }
            }
            continue;
        }

        // Enemy is missing in fog.
        ++missing_count;
        const float miss = static_cast<float>(h.missing_seconds);

        // Missing window curve calibrated against real replay data:
        // Active rotation window (4-35s) carries full weight; stale absences (>35s/55s)
        // decay sharply to avoid false alarms from jungle farming or dead/respawning heroes.
        float time_factor = 0.0f;
        float window_scale = 0.65f;
        if (miss >= 4.0f && miss <= 35.0f) {
            ++active_missing_count;
            const float arrival_ratio = miss / std::max(travel_sec, 6.0f);
            if (arrival_ratio >= 0.45f && arrival_ratio <= 2.2f) {
                time_factor = 1.0f;
            } else if (arrival_ratio < 0.45f) {
                time_factor = clamp_float(arrival_ratio / 0.45f, 0.15f, 1.0f);
            } else {
                time_factor = clamp_float(1.0f - (arrival_ratio - 2.2f) * 0.25f, 0.35f, 1.0f);
            }
        } else if (miss > 35.0f && miss <= 55.0f) {
            time_factor = 0.40f;
            window_scale = 0.25f;
        } else if (miss > 55.0f) {
            rep.individual_risk = 1.5f * h.threat_weight;
            total_enemy_pressure += rep.individual_risk;
            continue;
        } else {
            // Brief fog dip (< 4s)
            time_factor = 0.12f;
            window_scale = 0.50f;
        }

        // Velocity alignment: did they walk toward our position right before vanishing?
        float approach_bonus = 0.0f;
        const float dist = std::sqrt(dx * dx + dy * dy);
        const float speed = std::sqrt(h.velocity_x * h.velocity_x + h.velocity_y * h.velocity_y);
        if (dist > 0.03f && speed > 0.005f) {
            const float dot = (dx * h.velocity_x + dy * h.velocity_y) / (dist * speed);
            if (dot > 0.35f) {
                approach_bonus = 6.0f * dot;
            }
        }

        const float base_threat = clamp_float((18.0f * time_factor + approach_bonus) * h.threat_weight, 0.0f, 45.0f);
        rep.individual_risk = base_threat;
        total_enemy_pressure += base_threat * window_scale;
    }

    out.tracked_enemy_count = tracked_count;
    out.missing_enemy_count = missing_count;

    if (!snapshot.local_hero_alive || snapshot.clock_time < 0.0) {
        out.gank_risk_score = 0.0f;
        out.farm_risk_score = 0.0f;
        out.risk_level = GANK_RISK_LOW;
        out.should_trigger_ai = false;
        return true;
    }

    // Active rotation synergy + visible-plus-missing pincer synergy
    float synergy_bonus = 0.0f;
    if (active_missing_count >= 4) {
        synergy_bonus = 16.0f;
    } else if (active_missing_count == 3) {
        synergy_bonus = 9.0f;
    } else if (active_missing_count == 2) {
        synergy_bonus = 3.0f;
    }
    if (visible_close_count >= 1 && active_missing_count >= 1) {
        synergy_bonus += 8.0f * static_cast<float>(std::min(visible_close_count, 2));
    }

    // Vision / night penalty
    float env_modifier = 1.0f;
    if (snapshot.nightstalker_night) {
        env_modifier = 1.25f;
    } else if (!snapshot.daytime) {
        env_modifier = 1.16f;
    }

    // Exposure scales how punishable a gank is
    const float exposure_scale = 0.45f + 0.95f * exposure;
    float raw_gank_risk = (total_enemy_pressure + synergy_bonus) * env_modifier * exposure_scale;

    // Survivability adjustments
    const float hp = clamp_float(snapshot.local_hp_percent, 0.0f, 1.0f);
    if (hp < 0.55f) {
        raw_gank_risk += (0.55f - hp) * 38.0f;
    }
    if (snapshot.has_bkb_ready) raw_gank_risk -= 8.0f;
    if (snapshot.has_escape_ready) raw_gank_risk -= 7.0f;
    if (snapshot.has_tp_ready) raw_gank_risk -= 4.0f;

    out.gank_risk_score = clamp_float(raw_gank_risk, 0.0f, 100.0f);

    // Farm risk weights lane exposure more heavily than general gank risk.
    const float raw_farm_risk = out.gank_risk_score * 0.75f + exposure * 30.0f;
    out.farm_risk_score = clamp_float(raw_farm_risk, 0.0f, 100.0f);

    if (out.gank_risk_score >= 75.0f) {
        out.risk_level = GANK_RISK_CRITICAL;
    } else if (out.gank_risk_score >= 60.0f) {
        out.risk_level = GANK_RISK_HIGH;
    } else if (out.gank_risk_score >= 35.0f) {
        out.risk_level = GANK_RISK_MEDIUM;
    } else {
        out.risk_level = GANK_RISK_LOW;
    }

    // Event-driven AI trigger with cooldown and escalation hysteresis.
    const double cooldown = std::max(2.0, ai_cooldown_seconds);
    const bool cooldown_elapsed = !has_dispatched_ai_ || (snapshot.clock_time - last_ai_clock_ >= cooldown);
    const bool escalated = (out.risk_level >= GANK_RISK_HIGH && last_risk_level_ < out.risk_level);

    out.should_trigger_ai = !snapshot.paused &&
                            (out.risk_level >= GANK_RISK_HIGH) &&
                            (cooldown_elapsed || (escalated && (snapshot.clock_time - last_ai_clock_ >= 4.0)));

    last_risk_level_ = out.risk_level;
    return true;
}

} // namespace gank
