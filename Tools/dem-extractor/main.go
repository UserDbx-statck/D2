package main

import (
	"bufio"
	"encoding/csv"
	"encoding/json"
	"flag"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"

	"github.com/dotabuff/manta"
)

const (
	teamRadiant   = 2
	teamDire      = 3
	invalidHandle = uint64(16777215)
	worldMin      = -8200.0
	worldSpan     = 16400.0
	tickRate      = 30.0
)

// Matches DotaGankSense Swift TelemetryRecord schema so output JSONL works directly with `--eval`.
type TelemetryEnemySnapshot struct {
	HeroName       string  `json:"heroName"`
	VisibleNow     bool    `json:"visibleNow"`
	MissingSeconds float64 `json:"missingSeconds"`
	LastSeenZone   string  `json:"lastSeenZone"`
	LastSeenX      float64 `json:"lastSeenX"`
	LastSeenY      float64 `json:"lastSeenY"`
	IndividualRisk float64 `json:"individualRisk"`
}

type TelemetryRecord struct {
	WallTimestamp     float64                  `json:"wallTimestamp"`
	ClockTime         float64                  `json:"clockTime"`
	Paused            bool                     `json:"paused"`
	Daytime           bool                     `json:"daytime"`
	LocalHeroName     string                   `json:"localHeroName"`
	LocalHeroAlive    bool                     `json:"localHeroAlive"`
	LocalHPPercent    float64                  `json:"localHPPercent"`
	LocalZone         string                   `json:"localZone"`
	LaneExposure      float64                  `json:"laneExposure"`
	GankRiskScore     float64                  `json:"gankRiskScore"`
	FarmRiskScore     float64                  `json:"farmRiskScore"`
	RiskLevel         int32                    `json:"riskLevel"`
	MissingEnemyCount int32                    `json:"missingEnemyCount"`
	TrackedEnemyCount int32                    `json:"trackedEnemyCount"`
	ShouldTriggerAI   bool                     `json:"shouldTriggerAI"`
	Enemies           []TelemetryEnemySnapshot `json:"enemies"`
	CodexVerdict      *string                  `json:"codexVerdict"`
	CodexProbability  *int                     `json:"codexProbability"`
	CodexCalloutZH    *string                  `json:"codexCalloutZH"`
}

type unitState struct {
	entityID    int32
	className   string
	heroName    string
	team        int
	alive       bool
	hpPct       float64
	level       int
	worldX      float64
	worldY      float64
	dayVision   float64
	nightVision float64
	isHero      bool
	isWard      bool
	isTower     bool
	isCreep     bool
}

type enemyTrack struct {
	everSeen      bool
	visibleNow    bool
	lastSeenX     float64
	lastSeenY     float64
	lastSeenClock float64
	missingSec    float64
	vx            float64
	vy            float64
}

type heroTimelineSample struct {
	rec           TelemetryRecord
	worldX        float64
	worldY        float64
	nearbyEnemies int
}

func main() {
	demPath := flag.String("dem", "", "Path to a single .dem replay file")
	demDir := flag.String("dir", "", "Directory of .dem replay files for batch extraction")
	outDir := flag.String("out", "../../Datasets", "Output directory for JSONL logs and dataset.csv")
	inspect := flag.Bool("inspect", false, "Inspect entity property names from a real .dem")
	flag.Parse()

	if *demPath == "" && *demDir == "" {
		fmt.Fprintln(os.Stderr, "Usage: dem-extractor --dem <match.dem> | --dir <Replays/> [--out Datasets/] [--inspect]")
		os.Exit(1)
	}

	if *inspect {
		if *demPath == "" {
			fmt.Fprintln(os.Stderr, "--inspect requires --dem <match.dem>")
			os.Exit(1)
		}
		runInspect(*demPath)
		return
	}

	var files []string
	if *demPath != "" {
		files = append(files, *demPath)
	}
	if *demDir != "" {
		entries, err := os.ReadDir(*demDir)
		if err != nil {
			fmt.Fprintf(os.Stderr, "Failed to read dir %s: %v\n", *demDir, err)
			os.Exit(1)
		}
		for _, e := range entries {
			if !e.IsDir() && strings.HasSuffix(e.Name(), ".dem") {
				files = append(files, filepath.Join(*demDir, e.Name()))
			}
		}
		sort.Strings(files)
	}

	if len(files) == 0 {
		fmt.Fprintln(os.Stderr, "No .dem files found.")
		os.Exit(1)
	}

	if err := os.MkdirAll(*outDir, 0o755); err != nil {
		fmt.Fprintf(os.Stderr, "Failed to create output dir: %v\n", err)
		os.Exit(1)
	}

	csvPath := filepath.Join(*outDir, "dataset.csv")
	csvFile, err := os.Create(csvPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "Failed to create %s: %v\n", csvPath, err)
		os.Exit(1)
	}
	defer csvFile.Close()
	csvWriter := csv.NewWriter(csvFile)
	_ = csvWriter.Write([]string{
		"match_id", "hero", "team", "clock_time", "daytime", "hp_pct",
		"local_x", "local_y", "lane_exposure", "missing_enemies",
		"gank_risk_score", "farm_risk_score", "label_ganked_20s",
	})

	totalRows := 0
	totalPositives := 0

	for _, fpath := range files {
		matchID := strings.TrimSuffix(filepath.Base(fpath), ".dem")
		rows, pos, err := processReplay(fpath, matchID, *outDir, csvWriter)
		if err != nil {
			fmt.Fprintf(os.Stderr, "[Error] %s: %v\n", fpath, err)
			continue
		}
		totalRows += rows
		totalPositives += pos
	}

	csvWriter.Flush()
	fmt.Printf("[Done] Parsed %d replay(s) -> %d 1Hz hero samples (%d positive gank/death labels within 20s) -> %s\n",
		len(files), totalRows, totalPositives, csvPath)
}

func processReplay(demPath, matchID, outDir string, csvWriter *csv.Writer) (int, int, error) {
	f, err := os.Open(demPath)
	if err != nil {
		return 0, 0, err
	}
	defer f.Close()

	p, err := manta.NewStreamParser(f)
	if err != nil {
		return 0, 0, err
	}

	units := make(map[int32]*unitState)
	var (
		gameStartTime     float64
		gameState         int
		paused            bool
		nightstalkerNight bool
		netTimeOfDay      int
		lastSampleClock   = -9999.0
	)

	// Per-hero enemy trackers and recorded timeline
	trackers := make(map[string]map[string]*enemyTrack)
	timelines := make(map[string][]heroTimelineSample)
	heroTeams := make(map[string]int)

	p.OnEntity(func(e *manta.Entity, op manta.EntityOp) error {
		cls := e.GetClassName()
		id := e.GetIndex()

		if cls == "CDOTAGamerulesProxy" {
			if v, ok := getFloat(e, "m_pGameRules.m_flGameStartTime"); ok {
				gameStartTime = v
			}
			if v, ok := getInt(e, "m_pGameRules.m_nGameState"); ok {
				gameState = v
			}
			if v, ok := getBool(e, "m_pGameRules.m_bGamePaused"); ok {
				paused = v
			}
			if v, ok := getBool(e, "m_pGameRules.m_bIsNightstalkerNight"); ok {
				nightstalkerNight = v
			}
			if v, ok := getInt(e, "m_pGameRules.m_iNetTimeOfDay"); ok {
				netTimeOfDay = v
			}
			return nil
		}

		isHero := strings.HasPrefix(cls, "CDOTA_Unit_Hero_")
		isWard := cls == "CDOTA_NPC_Observer_Ward"
		isTower := cls == "CDOTA_BaseNPC_Tower"
		isCreep := cls == "CDOTA_BaseNPC_Creep_Lane" || cls == "CDOTA_BaseNPC_Creep_Siege"
		if !isHero && !isWard && !isTower && !isCreep {
			return nil
		}

		if op.Flag(manta.EntityOpDeleted) {
			delete(units, id)
			return nil
		}

		if isHero {
			// Skip illusions (replicating another hero model)
			if rep, ok := getUint(e, "m_hReplicatingOtherHeroModel"); ok && rep != invalidHandle {
				delete(units, id)
				return nil
			}
		}

		u, exists := units[id]
		if !exists {
			u = &unitState{
				entityID:    id,
				className:   cls,
				heroName:    strings.TrimPrefix(cls, "CDOTA_Unit_Hero_"),
				dayVision:   1800,
				nightVision: 800,
				isHero:      isHero,
				isWard:      isWard,
				isTower:     isTower,
				isCreep:     isCreep,
			}
			if isWard {
				u.dayVision, u.nightVision = 1600, 1600
			} else if isTower {
				u.dayVision, u.nightVision = 1900, 800
			} else if isCreep {
				u.dayVision, u.nightVision = 750, 750
			}
			units[id] = u
		}

		if v, ok := getInt(e, "m_iTeamNum"); ok {
			u.team = v
		}
		if v, ok := getInt(e, "m_lifeState"); ok {
			u.alive = (v == 0)
		}
		if cx, ok1 := getFloat(e, "CBodyComponent.m_cellX"); ok1 {
			vx, _ := getFloat(e, "CBodyComponent.m_vecX")
			u.worldX = cx*128.0 + vx - 16384.0
		}
		if cy, ok1 := getFloat(e, "CBodyComponent.m_cellY"); ok1 {
			vy, _ := getFloat(e, "CBodyComponent.m_vecY")
			u.worldY = cy*128.0 + vy - 16384.0
		}
		if isHero {
			hp, _ := getFloat(e, "m_iHealth")
			maxHP, _ := getFloat(e, "m_iMaxHealth")
			if maxHP > 0 {
				u.hpPct = clamp01(hp / maxHP)
			}
			if lvl, ok := getInt(e, "m_iCurrentLevel"); ok {
				u.level = lvl
			}
			if dv, ok := getFloat(e, "m_iDayTimeVisionRange"); ok && dv > 0 {
				u.dayVision = dv
			}
			if nv, ok := getFloat(e, "m_iNightTimeVisionRange"); ok && nv > 0 {
				u.nightVision = nv
			}
		}

		// Sample at 1 Hz once match is in progress (gameState == 5)
		if gameState == 5 && gameStartTime > 0 {
			clockTime := float64(p.Tick)/tickRate - gameStartTime
			if clockTime >= 0 && clockTime-lastSampleClock >= 1.0 {
				lastSampleClock = clockTime
				daytime := !nightstalkerNight && (netTimeOfDay >= 16384 && netTimeOfDay < 49152)
				sampleTick(clockTime, paused, daytime, nightstalkerNight, units, trackers, timelines, heroTeams)
			}
		}
		return nil
	})

	if err := p.Start(); err != nil {
		return 0, 0, err
	}

	// Write per-hero JSONL compatible with `DotaGankSense --eval` and append labeled rows to dataset.csv
	totalRows := 0
	totalPos := 0

	heroNames := make([]string, 0, len(timelines))
	for h := range timelines {
		heroNames = append(heroNames, h)
	}
	sort.Strings(heroNames)

	for _, hero := range heroNames {
		samples := timelines[hero]
		if len(samples) < 30 {
			continue
		}

		jsonlPath := filepath.Join(outDir, fmt.Sprintf("match_%s_%s.jsonl", matchID, strings.ToLower(hero)))
		jf, err := os.Create(jsonlPath)
		if err != nil {
			continue
		}
		bw := bufio.NewWriter(jf)
		for i, s := range samples {
			if b, err := json.Marshal(s.rec); err == nil {
				_, _ = bw.Write(b)
				_ = bw.WriteByte('\n')
			}

			// Compute 20-second lookahead ground-truth label for ML training
			if s.rec.LocalHeroAlive && !s.rec.Paused {
				label := 0
				for j := i + 1; j < len(samples) && samples[j].rec.ClockTime-s.rec.ClockTime <= 20.0; j++ {
					future := samples[j]
					if !future.rec.LocalHeroAlive {
						label = 1
						break
					}
					if s.rec.LocalHPPercent-future.rec.LocalHPPercent >= 0.45 && future.nearbyEnemies >= 2 {
						label = 1
						break
					}
				}
				teamStr := "Dire"
				if heroTeams[hero] == teamRadiant {
					teamStr = "Radiant"
				}
				_ = csvWriter.Write([]string{
					matchID,
					hero,
					teamStr,
					fmt.Sprintf("%.1f", s.rec.ClockTime),
					strconv.FormatBool(s.rec.Daytime),
					fmt.Sprintf("%.3f", s.rec.LocalHPPercent),
					fmt.Sprintf("%.4f", worldToNormX(s.worldX)),
					fmt.Sprintf("%.4f", worldToNormY(s.worldY)),
					fmt.Sprintf("%.4f", s.rec.LaneExposure),
					strconv.Itoa(int(s.rec.MissingEnemyCount)),
					fmt.Sprintf("%.2f", s.rec.GankRiskScore),
					fmt.Sprintf("%.2f", s.rec.FarmRiskScore),
					strconv.Itoa(label),
				})
				totalRows++
				if label == 1 {
					totalPos++
				}
			}
		}
		_ = bw.Flush()
		_ = jf.Close()
	}

	fmt.Printf("[Replay] %s: extracted %d hero timelines (%d labeled rows, %d positive)\n",
		matchID, len(heroNames), totalRows, totalPos)
	return totalRows, totalPos, nil
}

func sampleTick(
	clockTime float64,
	paused bool,
	daytime bool,
	nightstalkerNight bool,
	units map[int32]*unitState,
	trackers map[string]map[string]*enemyTrack,
	timelines map[string][]heroTimelineSample,
	heroTeams map[string]int,
) {
	var heroes []*unitState
	var radiantVision, direVision []*unitState

	for _, u := range units {
		if !u.alive {
			continue
		}
		if u.team == teamRadiant {
			radiantVision = append(radiantVision, u)
		} else if u.team == teamDire {
			direVision = append(direVision, u)
		}
		if u.isHero && (u.team == teamRadiant || u.team == teamDire) {
			heroes = append(heroes, u)
		}
	}
	// Also include dead heroes in perspective list so death transitions are recorded!
	allHeroes := make(map[string]*unitState)
	for _, u := range units {
		if u.isHero && (u.team == teamRadiant || u.team == teamDire) {
			allHeroes[u.heroName] = u
			heroTeams[u.heroName] = u.team
		}
	}

	for _, me := range allHeroes {
		isRadiant := (me.team == teamRadiant)
		myVisionUnits := direVision
		if isRadiant {
			myVisionUnits = radiantVision
		}

		if trackers[me.heroName] == nil {
			trackers[me.heroName] = make(map[string]*enemyTrack)
		}
		myTrack := trackers[me.heroName]

		localX := worldToNormX(me.worldX)
		localY := worldToNormY(me.worldY)
		exposure := computeLaneExposure(localX, localY, isRadiant)

		var enemySnaps []TelemetryEnemySnapshot
		var trackedCount, missingCount, activeMissingCount, visibleCloseCount int32
		totalPressure := 0.0
		nearbyEnemies := 0

		for _, other := range allHeroes {
			if other.team == me.team {
				continue
			}
			trackedCount++
			if other.alive && math.Hypot(other.worldX-me.worldX, other.worldY-me.worldY) <= 1400.0 {
				nearbyEnemies++
			}

			tr, ok := myTrack[other.heroName]
			if !ok {
				tr = &enemyTrack{lastSeenX: 0.5, lastSeenY: 0.5}
				myTrack[other.heroName] = tr
			}

			visible := other.alive && isVisibleToTeam(other, myVisionUnits, daytime)
			ex := worldToNormX(other.worldX)
			ey := worldToNormY(other.worldY)

			if visible {
				if tr.everSeen && !paused {
					dt := clockTime - tr.lastSeenClock
					if dt > 0.05 && dt < 10.0 {
						tr.vx = 0.6*((ex-tr.lastSeenX)/dt) + 0.4*tr.vx
						tr.vy = 0.6*((ey-tr.lastSeenY)/dt) + 0.4*tr.vy
					}
				}
				tr.everSeen = true
				tr.visibleNow = true
				tr.lastSeenX = ex
				tr.lastSeenY = ey
				tr.lastSeenClock = clockTime
				tr.missingSec = 0
			} else {
				tr.visibleNow = false
				if tr.everSeen && !paused {
					tr.missingSec = math.Max(0, clockTime-tr.lastSeenClock)
				}
			}

			indRisk := 0.0
			zone := "Unknown"
			if tr.everSeen {
				zone = classifyZone(tr.lastSeenX, tr.lastSeenY)
			}

			if !tr.everSeen {
				if clockTime > 20.0 {
					missingCount++
					indRisk = 4.0
					totalPressure += indRisk
				}
			} else {
				dx := localX - tr.lastSeenX
				dy := localY - tr.lastSeenY
				dist := math.Hypot(dx, dy)
				secPerUnit := 42.0
				if clockTime > 900.0 {
					secPerUnit = 36.0
				}
				travelSec := dist * secPerUnit

				if tr.visibleNow {
					if travelSec < 8.0 {
						indRisk = clamp((8.0-travelSec)*3.5, 0, 35)
						if indRisk >= 10.0 {
							visibleCloseCount++
							totalPressure += indRisk * 0.90
						}
					}
				} else {
					missingCount++
					miss := tr.missingSec
					if miss > 55.0 {
						indRisk = 1.5
						totalPressure += indRisk
					} else {
						timeFactor := 0.12
						winScale := 0.50
						if miss >= 4.0 && miss <= 35.0 {
							activeMissingCount++
							winScale = 0.65
							ratio := miss / math.Max(travelSec, 6.0)
							if ratio >= 0.45 && ratio <= 2.2 {
								timeFactor = 1.0
							} else if ratio < 0.45 {
								timeFactor = clamp(ratio/0.45, 0.15, 1.0)
							} else {
								timeFactor = clamp(1.0-(ratio-2.2)*0.25, 0.35, 1.0)
							}
						} else if miss > 35.0 {
							timeFactor = 0.40
							winScale = 0.25
						}
						approachBonus := 0.0
						speed := math.Hypot(tr.vx, tr.vy)
						if dist > 0.03 && speed > 0.005 {
							dot := (dx*tr.vx + dy*tr.vy) / (dist * speed)
							if dot > 0.35 {
								approachBonus = 6.0 * dot
							}
						}
						indRisk = clamp(18.0*timeFactor+approachBonus, 0, 45)
						totalPressure += indRisk * winScale
					}
				}
			}

			enemySnaps = append(enemySnaps, TelemetryEnemySnapshot{
				HeroName:       other.heroName,
				VisibleNow:     tr.visibleNow,
				MissingSeconds: tr.missingSec,
				LastSeenZone:   zone,
				LastSeenX:      tr.lastSeenX,
				LastSeenY:      tr.lastSeenY,
				IndividualRisk: indRisk,
			})
		}

		gankRisk := 0.0
		farmRisk := 0.0
		riskLevel := int32(0)
		if me.alive {
			synergyBonus := 0.0
			if activeMissingCount >= 4 {
				synergyBonus = 16.0
			} else if activeMissingCount == 3 {
				synergyBonus = 9.0
			} else if activeMissingCount == 2 {
				synergyBonus = 3.0
			}
			if visibleCloseCount >= 1 && activeMissingCount >= 1 {
				vc := visibleCloseCount
				if vc > 2 {
					vc = 2
				}
				synergyBonus += 8.0 * float64(vc)
			}
			envMod := 1.0
			if nightstalkerNight {
				envMod = 1.25
			} else if !daytime {
				envMod = 1.16
			}
			raw := (totalPressure + synergyBonus) * envMod * (0.45 + 0.95*exposure)
			if me.hpPct < 0.55 {
				raw += (0.55 - me.hpPct) * 38.0
			}
			gankRisk = clamp(raw, 0, 100)
			farmRisk = clamp(gankRisk*0.75+exposure*30.0, 0, 100)
			if gankRisk >= 75 {
				riskLevel = 3
			} else if gankRisk >= 60 {
				riskLevel = 2
			} else if gankRisk >= 35 {
				riskLevel = 1
			}
		}

		rec := TelemetryRecord{
			WallTimestamp:     clockTime,
			ClockTime:         clockTime,
			Paused:            paused,
			Daytime:           daytime,
			LocalHeroName:     me.heroName,
			LocalHeroAlive:    me.alive,
			LocalHPPercent:    me.hpPct,
			LocalZone:         classifyZone(localX, localY),
			LaneExposure:      exposure,
			GankRiskScore:     gankRisk,
			FarmRiskScore:     farmRisk,
			RiskLevel:         riskLevel,
			MissingEnemyCount: missingCount,
			TrackedEnemyCount: trackedCount,
			ShouldTriggerAI:   !paused && riskLevel >= 2,
			Enemies:           enemySnaps,
		}
		timelines[me.heroName] = append(timelines[me.heroName], heroTimelineSample{
			rec:           rec,
			worldX:        me.worldX,
			worldY:        me.worldY,
			nearbyEnemies: nearbyEnemies,
		})
	}
}

func isVisibleToTeam(target *unitState, teamUnits []*unitState, daytime bool) bool {
	for _, v := range teamUnits {
		r := v.nightVision
		if daytime {
			r = v.dayVision
		}
		dx := target.worldX - v.worldX
		dy := target.worldY - v.worldY
		if dx*dx+dy*dy <= r*r {
			return true
		}
	}
	return false
}

func worldToNormX(wx float64) float64 {
	return clamp01((wx - worldMin) / worldSpan)
}

func worldToNormY(wy float64) float64 {
	return clamp01(1.0 - (wy-worldMin)/worldSpan)
}

func computeLaneExposure(x, y float64, isRadiant bool) float64 {
	bx, by := 0.88, 0.12
	if isRadiant {
		bx, by = 0.12, 0.88
	}
	return clamp01(math.Hypot(x-bx, y-by) / 0.95)
}

func classifyZone(x, y float64) string {
	x, y = clamp01(x), clamp01(y)
	if x < 0.25 && y > 0.75 {
		return "Radiant Base"
	}
	if x > 0.75 && y < 0.25 {
		return "Dire Base"
	}
	if x < 0.16 && y < 0.16 {
		return "Top-Left Corner / Roshan Pit"
	}
	if x > 0.84 && y > 0.84 {
		return "Bot-Right Corner / Roshan Pit"
	}
	if math.Abs((x+y)-1.0) < 0.11 {
		if x < 0.42 {
			return "Radiant Mid Lane"
		}
		if x > 0.58 {
			return "Dire Mid Lane"
		}
		return "Mid River"
	}
	if math.Abs(y-x) < 0.09 && x > 0.22 && x < 0.78 {
		if x < 0.50 {
			return "Top River / Rune"
		}
		return "Bot River / Rune"
	}
	if x < 0.16 || y < 0.16 {
		return "Top Lane"
	}
	if x > 0.84 || y > 0.84 {
		return "Bot Lane"
	}
	if x+y > 1.0 {
		if x < 0.50 {
			return "Radiant Triangle / Safe Jungle"
		}
		return "Radiant Bot Jungle"
	}
	if x < 0.50 {
		return "Dire Top Jungle"
	}
	return "Dire Triangle / Safe Jungle"
}

func clamp01(v float64) float64 { return clamp(v, 0, 1) }
func clamp(v, lo, hi float64) float64 {
	if math.IsNaN(v) || math.IsInf(v, 0) {
		return lo
	}
	if v < lo {
		return lo
	}
	if v > hi {
		return hi
	}
	return v
}

func getFloat(e *manta.Entity, key string) (float64, bool) {
	v := e.Get(key)
	if v == nil {
		return 0, false
	}
	switch n := v.(type) {
	case float32:
		return float64(n), true
	case float64:
		return n, true
	case int32:
		return float64(n), true
	case int64:
		return float64(n), true
	case uint32:
		return float64(n), true
	case uint64:
		return float64(n), true
	case int:
		return float64(n), true
	}
	return 0, false
}

func getInt(e *manta.Entity, key string) (int, bool) {
	f, ok := getFloat(e, key)
	return int(f), ok
}

func getUint(e *manta.Entity, key string) (uint64, bool) {
	v := e.Get(key)
	if v == nil {
		return 0, false
	}
	switch n := v.(type) {
	case uint32:
		return uint64(n), true
	case uint64:
		return n, true
	case int32:
		if n >= 0 {
			return uint64(n), true
		}
	case int64:
		if n >= 0 {
			return uint64(n), true
		}
	}
	return 0, false
}

func getBool(e *manta.Entity, key string) (bool, bool) {
	v := e.Get(key)
	if v == nil {
		return false, false
	}
	b, ok := v.(bool)
	return b, ok
}

func runInspect(demPath string) {
	f, err := os.Open(demPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "Failed to open %s: %v\n", demPath, err)
		os.Exit(1)
	}
	defer f.Close()
	p, err := manta.NewStreamParser(f)
	if err != nil {
		fmt.Fprintf(os.Stderr, "Failed to create manta parser: %v\n", err)
		os.Exit(1)
	}
	inspectedHero, inspectedRules := false, false
	p.OnEntity(func(e *manta.Entity, op manta.EntityOp) error {
		cls := e.GetClassName()
		if !inspectedRules && cls == "CDOTAGamerulesProxy" && p.Tick > 15000 {
			inspectedRules = true
			fmt.Printf("=== Class: %s (tick %d) ===\n", cls, p.Tick)
			printMatchingKeys(e.Map(), []string{"Time", "Clock", "Pause", "Day", "Night", "State"})
		}
		if !inspectedHero && strings.HasPrefix(cls, "CDOTA_Unit_Hero_") && p.Tick > 15000 {
			inspectedHero = true
			fmt.Printf("=== Class: %s (tick %d) ===\n", cls, p.Tick)
			printMatchingKeys(e.Map(), []string{"cell", "vec", "Team", "Health", "Life", "Vision", "Replicat", "Level"})
		}
		if inspectedHero && inspectedRules {
			p.Stop()
		}
		return nil
	})
	_ = p.Start()
}

func printMatchingKeys(m map[string]any, filters []string) {
	keys := make([]string, 0, len(m))
	for k := range m {
		for _, flt := range filters {
			if strings.Contains(strings.ToLower(k), strings.ToLower(flt)) {
				keys = append(keys, k)
				break
			}
		}
	}
	sort.Strings(keys)
	for _, k := range keys {
		fmt.Printf("  %s = %v\n", k, m[k])
	}
}
