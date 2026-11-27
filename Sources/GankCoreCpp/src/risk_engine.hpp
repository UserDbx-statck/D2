#ifndef GANK_RISK_ENGINE_HPP
#define GANK_RISK_ENGINE_HPP

#include "gank_core.h"
#include "minimap_tracker.hpp"

namespace gank {

class RiskEngine {
public:
    RiskEngine() = default;

    void reset();

    bool evaluate(
        const MinimapTracker& tracker,
        const GankMatchSnapshot& snapshot,
        double ai_cooldown_seconds,
        GankAssessment& out
    );

    void mark_ai_dispatched(double clock_time);

private:
    static float compute_lane_exposure(float x, float y, bool team_is_radiant);
    static float estimate_travel_seconds(float dx, float dy, double clock_time);

    bool has_dispatched_ai_ = false;
    double last_ai_clock_ = -1e9;
    GankRiskLevel last_risk_level_ = GANK_RISK_LOW;
};

} // namespace gank

#endif // GANK_RISK_ENGINE_HPP
