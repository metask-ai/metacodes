use std::f32::consts::PI;
use std::f32::consts::TAU;
use std::time::Duration;

use ratatui::style::Color;
use ratatui::style::Modifier;
use ratatui::style::Style;
use ratatui::text::Line;
use ratatui::text::Span;

use super::color::ColorCapability;
use super::theme::Variant;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ColorMode {
    None,
    Basic16,
    Extended256,
    Truecolor,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Background {
    Dark,
    Light,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SplashStyle {
    pub mode: ColorMode,
    pub bg: Background,
}

pub const DURATION: f32 = 1.5;
pub const FRAME: Duration = Duration::from_millis(33);
pub const DISABLE_ENV: &str = "METACODES_NO_STARTUP_ANIMATION";

const SIM_DT: f32 = 1.0 / 60.0;
const GATHER_START: f32 = 0.30;
const STAGGER: f32 = 0.35;
const GATHER_DUR: f32 = 0.50;
const INK_LAG: f32 = 0.25;
const INK_DUR: f32 = 0.35;
const GLINT_START: f32 = 1.05;
const GLINT_DUR: f32 = 0.40;

pub const WORDMARK: &str = "Metask Lab";
const X_HEIGHT: f32 = 0.70;
const STROKE_R: f32 = 0.085;
const TRACKING: f32 = 0.13;

type Pt = [f32; 2];

#[derive(Clone, Copy)]
struct Arc {
    cx: f32,
    cy: f32,
    rx: f32,
    ry: f32,
    a0: f32,
    a1: f32,
}

#[derive(Clone, Copy)]
enum Prim {
    Poly(&'static [Pt]),
    Arc(Arc),
}

struct GlyphDef {
    width: f32,
    prims: Vec<Prim>,
}

const XH: f32 = X_HEIGHT;

fn arc(cx: f32, cy: f32, rx: f32, ry: f32, a0: f32, a1: f32) -> Prim {
    Prim::Arc(Arc {
        cx,
        cy,
        rx,
        ry,
        a0,
        a1,
    })
}

fn glyph_def(ch: char) -> GlyphDef {
    match ch {
        'M' => GlyphDef {
            width: 0.78,
            prims: vec![
                Prim::Poly(&[[0.0, 0.0], [0.0, 1.0]]),
                Prim::Poly(&[[0.0, 1.0], [0.39, 0.38], [0.78, 1.0]]),
                Prim::Poly(&[[0.78, 1.0], [0.78, 0.0]]),
            ],
        },
        'e' => GlyphDef {
            width: 0.60,
            prims: vec![
                Prim::Poly(&[[0.0, XH / 2.0], [0.60, XH / 2.0]]),
                arc(0.30, XH / 2.0, 0.30, XH / 2.0, 0.0, 318.0),
            ],
        },
        't' => GlyphDef {
            width: 0.42,
            prims: vec![
                Prim::Poly(&[[0.16, 0.95], [0.16, 0.14]]),
                arc(0.32, 0.14, 0.16, 0.14, 180.0, 280.0),
                Prim::Poly(&[[0.0, XH], [0.40, XH]]),
            ],
        },
        'a' => GlyphDef {
            width: 0.58,
            prims: vec![
                arc(0.29, XH / 2.0, 0.29, XH / 2.0, 0.0, 360.0),
                Prim::Poly(&[[0.58, XH], [0.58, 0.0]]),
            ],
        },
        's' => GlyphDef {
            width: 0.50,
            prims: vec![
                arc(0.25, XH * 0.74, 0.25, XH * 0.26, 25.0, 270.0),
                arc(0.25, XH * 0.26, 0.25, XH * 0.26, 90.0, -155.0),
            ],
        },
        'k' => GlyphDef {
            width: 0.50,
            prims: vec![
                Prim::Poly(&[[0.0, 0.0], [0.0, 1.0]]),
                Prim::Poly(&[[0.50, XH], [0.02, XH * 0.36]]),
                Prim::Poly(&[[0.17, XH * 0.5], [0.50, 0.0]]),
            ],
        },
        'L' => GlyphDef {
            width: 0.48,
            prims: vec![Prim::Poly(&[[0.0, 1.0], [0.0, 0.0], [0.48, 0.0]])],
        },
        'b' => GlyphDef {
            width: 0.58,
            prims: vec![
                Prim::Poly(&[[0.0, 1.0], [0.0, 0.0]]),
                arc(0.29, XH / 2.0, 0.29, XH / 2.0, 0.0, 360.0),
            ],
        },
        _ => GlyphDef {
            width: 0.18,
            prims: Vec::new(),
        },
    }
}

pub fn word_width_em() -> f32 {
    let mut x = STROKE_R;
    for ch in WORDMARK.chars() {
        x += glyph_def(ch).width + 2.0 * STROKE_R + TRACKING;
    }
    x - TRACKING - STROKE_R
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Layout {
    pub cols: u16,
    pub rows: u16,
    pub scale: f32,
    pub origin_x: f32,
    pub baseline: f32,
}

pub const MIN_SCALE: f32 = 8.0;
pub const MAX_SCALE: f32 = 16.0;
const MARGIN_COLS: u16 = 2;

pub fn layout_for(term_cols: u16, term_rows: u16) -> Option<Layout> {
    let width_em = word_width_em();
    let avail_cols = term_cols.saturating_sub(2 * MARGIN_COLS) as f32;
    let max_cap_rows = term_rows.saturating_sub(4) as f32;
    let scale = (avail_cols / width_em)
        .min(MAX_SCALE)
        .min(2.0 * max_cap_rows);
    if scale.is_nan() || scale < MIN_SCALE {
        return None;
    }
    let cap_rows = (scale / 2.0).ceil() as u16;
    let rows = cap_rows + 2;
    let cols_f = term_cols as f32;
    let cap_top = 2.0 + (cap_rows as f32 * 2.0 - scale) / 2.0;
    Some(Layout {
        cols: term_cols,
        rows,
        scale,
        origin_x: ((cols_f - width_em * scale) / 2.0).round(),
        baseline: cap_top + scale,
    })
}

#[derive(Clone, Copy)]
struct RampVariant {
    ch: u8,
    bold: bool,
    ink: f32,
}

const RAMP_RAW: [(u8, bool, f32); 16] = [
    (b'L', false, 0.391),
    (b't', false, 0.392),
    (b's', false, 0.440),
    (b'e', false, 0.510),
    (b'a', false, 0.517),
    (b'k', false, 0.525),
    (b'L', true, 0.534),
    (b't', true, 0.536),
    (b's', true, 0.579),
    (b'b', false, 0.597),
    (b'a', true, 0.663),
    (b'e', true, 0.665),
    (b'k', true, 0.700),
    (b'b', true, 0.774),
    (b'M', false, 0.784),
    (b'M', true, 1.000),
];

fn ramp() -> [RampVariant; 16] {
    let lo = RAMP_RAW[0].2;
    RAMP_RAW.map(|(ch, bold, ink)| RampVariant {
        ch,
        bold,
        ink: (ink - lo) / (1.0 - lo),
    })
}

const INK_TOLERANCE: f32 = 0.07;
const CORE_AT: f32 = 0.85;
const SPELLED: &[u8] = b"MetaskLab";

fn pick_variant(ramp: &[RampVariant; 16], b: f32, h: u32) -> RampVariant {
    let target = ((b - BLANK_BELOW) / (1.0 - BLANK_BELOW)).clamp(0.0, 1.0);
    let mut nearest = 0;
    for (i, v) in ramp.iter().enumerate() {
        if (v.ink - target).abs() < (ramp[nearest].ink - target).abs() {
            nearest = i;
        }
    }
    let picks: Vec<usize> = ramp
        .iter()
        .enumerate()
        .filter(|(_, v)| (v.ink - target).abs() <= INK_TOLERANCE)
        .map(|(i, _)| i)
        .collect();
    if picks.is_empty() {
        return ramp[nearest];
    }
    ramp[picks[h as usize % picks.len()]]
}

pub const TIERS: u8 = 12;
const BLANK_BELOW: f32 = 0.045;
const MONO_MIN_TIER: u8 = 5;

type Rgb = [u8; 3];

const GRADIENT_DARK: [(f32, [f32; 3]); 6] = [
    (0.00, [22.0, 16.0, 46.0]),
    (0.22, [48.0, 34.0, 98.0]),
    (0.45, [96.0, 74.0, 176.0]),
    (0.70, [168.0, 148.0, 246.0]),
    (0.88, [226.0, 216.0, 252.0]),
    (1.00, [250.0, 253.0, 255.0]),
];
const GRADIENT_LIGHT: [(f32, [f32; 3]); 6] = [
    (0.00, [206.0, 204.0, 230.0]),
    (0.22, [170.0, 164.0, 210.0]),
    (0.45, [118.0, 100.0, 186.0]),
    (0.70, [91.0, 70.0, 184.0]),
    (0.88, [52.0, 36.0, 118.0]),
    (1.00, [24.0, 14.0, 60.0]),
];

fn sample_gradient(stops: &[(f32, [f32; 3])], x: f32) -> Rgb {
    let mut i = 1;
    while i < stops.len() - 1 && stops[i].0 < x {
        i += 1;
    }
    let (a_at, a) = stops[i - 1];
    let (b_at, b) = stops[i];
    let f = ((x - a_at) / (b_at - a_at)).clamp(0.0, 1.0);
    let mut out = [0u8; 3];
    for c in 0..3 {
        out[c] = (a[c] + (b[c] - a[c]) * f).round() as u8;
    }
    out
}

fn nearest256(rgb: Rgb) -> u8 {
    let levels = [0i32, 95, 135, 175, 215, 255];
    let sq = |x: i32| x * x;
    let (r0, g0, b0) = (rgb[0] as i32, rgb[1] as i32, rgb[2] as i32);
    let mut best = 16u8;
    let mut best_d = i32::MAX;
    for r in 0..6 {
        for g in 0..6 {
            for b in 0..6 {
                let d = sq(levels[r] - r0) + sq(levels[g] - g0) + sq(levels[b] - b0);
                if d < best_d {
                    best_d = d;
                    best = (16 + 36 * r + 6 * g + b) as u8;
                }
            }
        }
    }
    for i in 0..24 {
        let v = 8 + 10 * i;
        let d = sq(v - r0) + sq(v - g0) + sq(v - b0);
        if d < best_d {
            best_d = d;
            best = (232 + i) as u8;
        }
    }
    best
}

pub fn tier_rgb(bg: Background, tier: u8) -> Rgb {
    if tier == 0 {
        return [0, 0, 0];
    }
    let stops: &[(f32, [f32; 3])] = match bg {
        Background::Dark => &GRADIENT_DARK,
        Background::Light => &GRADIENT_LIGHT,
    };
    sample_gradient(stops, (tier as f32 - 0.5) / TIERS as f32)
}

pub fn tier_index(bg: Background, tier: u8) -> u8 {
    if tier == 0 {
        return 0;
    }
    nearest256(tier_rgb(bg, tier))
}

fn basic_tier(bg: Background, tier: u8) -> (bool, Color) {
    match bg {
        Background::Dark => match tier {
            0..=2 => (true, Color::Magenta),
            3..=7 => (false, Color::Magenta),
            8..=10 => (false, Color::LightMagenta),
            _ => (false, Color::White),
        },
        Background::Light => match tier {
            0..=2 => (true, Color::LightMagenta),
            3..=5 => (false, Color::LightMagenta),
            6..=9 => (false, Color::Magenta),
            _ => (false, Color::Black),
        },
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Ink {
    pub ch: u8,
    pub tier: u8,
    pub bold: bool,
    pub italic: bool,
}

#[derive(Clone, Copy)]
struct Particle {
    x: f32,
    y: f32,
    vx: f32,
    vy: f32,
    tx: f32,
    ty: f32,
    start: f32,
    px: f32,
    py: f32,
}

#[derive(Clone, Copy)]
struct Seg {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
}

#[derive(Clone, Copy)]
struct Bounds {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    first: usize,
    end: usize,
}

const SX_PER_COL: usize = 2;
const SY_PER_ROW: usize = 4;
const SAMPLE_STEP: f32 = 0.5;
const HALO_AMP: f32 = 0.16;
const HALO_WIDTH: f32 = 0.7;
const HALO_REACH: f32 = 4.0;
const TARGET_SPACING: f32 = 0.85;
const MAX_PARTICLES: usize = 900;
const STAMP_RADIUS: f32 = 1.4;
const STAMP_AMP: f32 = 0.42;
const FIELD_DECAY: f32 = 0.80;

struct Rng(u64);

impl Rng {
    fn new(seed: u64) -> Self {
        Self(seed ^ 0x9E37_79B9_7F4A_7C15 | 1)
    }

    fn next(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.0 = x;
        x.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }

    fn float(&mut self) -> f32 {
        (self.next() >> 40) as f32 / (1u64 << 24) as f32
    }
}

pub struct Splash {
    pub layout: Layout,
    pub style: SplashStyle,
    fw: usize,
    fh: usize,
    dist: Vec<f32>,
    field: Vec<f32>,
    particles: Vec<Particle>,
    pub cells: Vec<Option<Ink>>,
    rng: Rng,
    steps: u32,
    word_left: f32,
    word_width: f32,
    ramp: [RampVariant; 16],
}

impl Splash {
    pub fn new(layout: Layout, style: SplashStyle, seed: u64) -> Self {
        let fw = layout.cols as usize * SX_PER_COL;
        let fh = layout.rows as usize * SY_PER_ROW;
        let (segs, boxes) = build_segments(layout);
        let mut dist = vec![0.0; fw * fh];
        fill_distance(&mut dist, fw, fh, &segs, &boxes);
        let mut sp = Self {
            layout,
            style,
            fw,
            fh,
            dist,
            field: vec![0.0; fw * fh],
            particles: Vec::new(),
            cells: vec![None; layout.cols as usize * layout.rows as usize],
            rng: Rng::new(seed),
            steps: 0,
            word_left: layout.origin_x,
            word_width: word_width_em() * layout.scale,
            ramp: ramp(),
        };
        sp.particles = sp.spawn_particles(&segs);
        for _ in 0..4 {
            for v in sp.field.iter_mut() {
                *v *= FIELD_DECAY;
            }
            let ps = sp.particles.clone();
            for p in ps {
                sp.splat(p.x, p.y, 1.0);
            }
        }
        sp
    }

    fn region_h(&self) -> f32 {
        self.layout.rows as f32 * 2.0
    }

    fn attractor(&self, which: u8, t: f32) -> Pt {
        let cx = self.word_left + self.word_width / 2.0;
        let cy = self.region_h() / 2.0;
        let w = self.word_width;
        let h = self.region_h();
        if which == 0 {
            [
                cx - 0.24 * w + 0.07 * w * (2.3 * t).cos(),
                cy + 0.26 * h * (3.1 * t).sin(),
            ]
        } else {
            [
                cx + 0.24 * w + 0.07 * w * (2.7 * t + PI).cos(),
                cy + 0.26 * h * (2.2 * t + PI).sin(),
            ]
        }
    }

    fn spawn_particles(&mut self, segs: &[Seg]) -> Vec<Particle> {
        let total: f32 = segs.iter().map(seg_len).sum();
        let spacing = TARGET_SPACING.max(total / MAX_PARTICLES as f32);
        let mut list = Vec::new();
        for s in segs {
            let n = ((seg_len(s) / spacing).round() as usize).max(1);
            for k in 0..n {
                if list.len() >= MAX_PARTICLES {
                    break;
                }
                let f = (k as f32 + 0.5) / n as f32;
                let tx = s.x0 + (s.x1 - s.x0) * f;
                let ty = s.y0 + (s.y1 - s.y0) * f;
                let u = ((tx - self.word_left) / self.word_width).clamp(0.0, 1.0);
                let orb = if u < 0.5 { 0 } else { 1 };
                let home = self.attractor(orb, 0.0);
                let ang = self.rng.float() * TAU;
                let rad = self.rng.float().sqrt();
                let x = home[0] + ang.cos() * rad * 0.07 * self.word_width;
                let y = home[1] + ang.sin() * rad * 0.28 * self.region_h();
                let vx = (self.rng.float() - 0.5) * 0.8;
                let vy = (self.rng.float() - 0.5) * 0.8;
                let start = GATHER_START + u * STAGGER + self.rng.float() * 0.06;
                list.push(Particle {
                    x,
                    y,
                    vx,
                    vy,
                    tx,
                    ty,
                    start,
                    px: x,
                    py: y,
                });
            }
        }
        list
    }

    pub fn advance_to(&mut self, t: f32) {
        let target = (t / SIM_DT).floor().max(0.0) as u32;
        while self.steps < target {
            self.step();
        }
    }

    fn step(&mut self) {
        self.steps += 1;
        let t = self.steps as f32 * SIM_DT;
        let a0 = self.attractor(0, t);
        let a1 = self.attractor(1, t);
        let h = self.region_h();
        for v in self.field.iter_mut() {
            *v *= FIELD_DECAY;
        }
        for i in 0..self.particles.len() {
            let mut p = self.particles[i];
            let (d0x, d0y) = (a0[0] - p.x, a0[1] - p.y);
            let (d1x, d1y) = (a1[0] - p.x, a1[1] - p.y);
            let n0 = d0x * d0x + d0y * d0y;
            let n1 = d1x * d1x + d1y * d1y;
            let near0 = n0 < n1;
            let (dx, dy) = if near0 { (d0x, d0y) } else { (d1x, d1y) };
            let d = n0.min(n1).sqrt() + 1.0;
            let force = if near0 { 0.20 } else { 0.14 };
            p.vx += dx / d * force + (self.rng.float() - 0.5) * 0.30;
            p.vy += dy / d * force * 0.6 + (self.rng.float() - 0.5) * 0.18;
            p.vx *= 0.94;
            p.vy *= 0.94;
            p.x += p.vx;
            p.y = (p.y + p.vy).clamp(-1.0, h + 1.0);
            let e = ease_in_out(((t - p.start) / GATHER_DUR).clamp(0.0, 1.0));
            let x = p.x + (p.tx - p.x) * e;
            let y = p.y + (p.ty - p.y) * e;
            let len = ((x - p.px) * (x - p.px) + (y - p.py) * (y - p.py))
                .sqrt()
                .min(5.0 * STAMP_RADIUS);
            let n = (len / STAMP_RADIUS).ceil() as usize + 1;
            for k in 0..n {
                let f = (k as f32 + 1.0) / n as f32;
                self.splat(p.px + (x - p.px) * f, p.py + (y - p.py) * f, 1.0 / n as f32);
            }
            p.px = x;
            p.py = y;
            self.particles[i] = p;
        }
    }

    fn splat(&mut self, x: f32, y: f32, weight: f32) {
        let w_units = self.fw as f32 * SAMPLE_STEP;
        let h_units = self.fh as f32 * SAMPLE_STEP;
        if !(x > -STAMP_RADIUS
            && x < w_units + STAMP_RADIUS
            && y > -STAMP_RADIUS
            && y < h_units + STAMP_RADIUS)
        {
            return;
        }
        let r_samples = STAMP_RADIUS / SAMPLE_STEP;
        let ci = (x / SAMPLE_STEP).floor() as i32;
        let cj = (y / SAMPLE_STEP).floor() as i32;
        let reach = r_samples.ceil() as i32;
        for j in cj - reach..=cj + reach {
            if j < 0 || j >= self.fh as i32 {
                continue;
            }
            for i in ci - reach..=ci + reach {
                if i < 0 || i >= self.fw as i32 {
                    continue;
                }
                let sxp = (i as f32 + 0.5) * SAMPLE_STEP;
                let syp = (j as f32 + 0.5) * SAMPLE_STEP;
                let nd = ((sxp - x) * (sxp - x) + (syp - y) * (syp - y)).sqrt() / STAMP_RADIUS;
                let a = sprite_alpha(nd) * STAMP_AMP * weight;
                if a == 0.0 {
                    continue;
                }
                let idx = j as usize * self.fw + i as usize;
                self.field[idx] = (self.field[idx] + a).min(1.0);
            }
        }
    }

    fn ink_at(&self, x: f32, t: f32) -> f32 {
        let u = ((x - self.word_left) / self.word_width).clamp(0.0, 1.0);
        let begin = GATHER_START + u * STAGGER + INK_LAG;
        smoothstep(((t - begin) / INK_DUR).clamp(0.0, 1.0))
    }

    pub fn compose(&mut self, t: f32, frame: u32) {
        self.compose_inner(t, frame, false);
    }

    pub fn compose_final(&mut self) {
        self.compose_inner(DURATION, 0, true);
    }

    fn compose_inner(&mut self, t: f32, frame: u32, settled: bool) {
        let cols = self.layout.cols as usize;
        let r_units = STROKE_R * self.layout.scale;
        let glint_on = !settled && (GLINT_START..GLINT_START + GLINT_DUR).contains(&t);
        let glint_x =
            self.word_left - 6.0 + (self.word_width + 12.0) * ((t - GLINT_START) / GLINT_DUR);
        let mid_y = self.layout.baseline - self.layout.scale / 2.0;
        let salt = if settled { 0 } else { frame };
        for row in 0..self.layout.rows as usize {
            for col in 0..cols {
                let mut cover_sum = 0.0;
                let mut halo_sum = 0.0;
                let mut flight_sum = 0.0;
                let cx = col as f32 + 0.5;
                for sj in 0..SY_PER_ROW {
                    let j = row * SY_PER_ROW + sj;
                    for si in 0..SX_PER_COL {
                        let idx = j * self.fw + col * SX_PER_COL + si;
                        let edge = self.dist[idx] - r_units;
                        cover_sum += (0.5 - edge).clamp(0.0, 1.0);
                        if edge > 0.0 {
                            halo_sum += HALO_AMP * (-edge / HALO_WIDTH).exp();
                        }
                        flight_sum += self.field[idx];
                    }
                }
                let per = (SX_PER_COL * SY_PER_ROW) as f32;
                let cover = cover_sum / per;
                let ink = if settled { 1.0 } else { self.ink_at(cx, t) };
                let glyph = sharpen(cover).max(halo_sum / per) * ink;
                let flight = if settled {
                    0.0
                } else {
                    (flight_sum / per).min(1.0) * (1.0 - 0.8 * ink)
                };
                let mut b = 1.0 - (1.0 - glyph) * (1.0 - flight);
                let mut glint = false;
                if glint_on && cover > 0.35 {
                    let cy = (row as f32 + 0.5) * 2.0;
                    let q = (cx - glint_x + (cy - mid_y) * 0.6) / 2.2;
                    let shine = (-q * q).exp();
                    if shine > 0.45 {
                        glint = true;
                    }
                    b = b.max(shine);
                }
                let out = &mut self.cells[row * cols + col];
                if b < BLANK_BELOW {
                    *out = None;
                    continue;
                }
                let h = hash3(col as u32, row as u32, salt);
                let v = if b >= CORE_AT && self.style.mode != ColorMode::None {
                    RampVariant {
                        ch: SPELLED[(col + row * 4) % SPELLED.len()],
                        bold: true,
                        ink: 1.0,
                    }
                } else {
                    pick_variant(&self.ramp, b, h)
                };
                let tier = (b * TIERS as f32).ceil().clamp(1.0, TIERS as f32) as u8;
                *out = Some(Ink {
                    ch: v.ch,
                    tier: if glint { TIERS } else { tier },
                    bold: v.bold || glint,
                    italic: flight > glyph,
                });
            }
        }
    }

    pub fn visible(&self, ink: Option<Ink>) -> Option<Ink> {
        ink.filter(|i| self.style.mode != ColorMode::None || i.tier >= MONO_MIN_TIER)
    }

    pub fn ink_style(&self, ink: Ink) -> Style {
        if self.style.mode == ColorMode::None {
            return Style::default();
        }
        let mut style = Style::default();
        if ink.bold {
            style = style.add_modifier(Modifier::BOLD);
        }
        if ink.italic {
            style = style.add_modifier(Modifier::ITALIC);
        }
        match self.style.mode {
            ColorMode::None => style,
            ColorMode::Truecolor => {
                let [r, g, b] = tier_rgb(self.style.bg, ink.tier);
                style.fg(Color::Rgb(r, g, b))
            }
            ColorMode::Extended256 => style.fg(Color::Indexed(tier_index(self.style.bg, ink.tier))),
            ColorMode::Basic16 => {
                let (dim, color) = basic_tier(self.style.bg, ink.tier);
                if dim && !ink.bold {
                    style = style.add_modifier(Modifier::DIM);
                }
                style.fg(color)
            }
        }
    }

    pub fn lines(&self) -> Vec<Line<'static>> {
        let cols = self.layout.cols as usize;
        (0..self.layout.rows as usize)
            .map(|row| {
                let line = &self.cells[row * cols..(row + 1) * cols];
                let end = line[..cols.saturating_sub(1)]
                    .iter()
                    .rposition(|c| self.visible(*c).is_some())
                    .map_or(0, |i| i + 1);
                let mut spans: Vec<Span<'static>> = Vec::new();
                let mut pen: Option<(Style, String)> = None;
                for c in &line[..end] {
                    let (style, ch) = match self.visible(*c) {
                        Some(ink) => (self.ink_style(ink), ink.ch as char),
                        None => (Style::default(), ' '),
                    };
                    match &mut pen {
                        Some((s, text)) if *s == style => text.push(ch),
                        _ => {
                            if let Some((s, text)) = pen.take() {
                                spans.push(Span::styled(text, s));
                            }
                            pen = Some((style, ch.to_string()));
                        }
                    }
                }
                if let Some((s, text)) = pen {
                    spans.push(Span::styled(text, s));
                }
                Line::from(spans)
            })
            .collect()
    }
}

fn build_segments(layout: Layout) -> (Vec<Seg>, Vec<Bounds>) {
    let s = layout.scale;
    let mut segs = Vec::new();
    let mut boxes = Vec::new();
    let mut pen = STROKE_R;
    for ch in WORDMARK.chars() {
        let g = glyph_def(ch);
        let first = segs.len();
        for prim in &g.prims {
            match prim {
                Prim::Poly(pts) => {
                    for w in pts.windows(2) {
                        segs.push(to_units(layout, pen, w[0], w[1]));
                    }
                }
                Prim::Arc(a) => {
                    let sweep = a.a1 - a.a0;
                    let n = ((sweep.abs() / 12.0).ceil() as usize).max(4);
                    let mut prev = arc_point(a, a.a0);
                    for k in 1..=n {
                        let cur = arc_point(a, a.a0 + sweep * k as f32 / n as f32);
                        segs.push(to_units(layout, pen, prev, cur));
                        prev = cur;
                    }
                }
            }
        }
        if segs.len() > first {
            boxes.push(Bounds {
                x0: layout.origin_x + (pen - STROKE_R) * s - HALO_REACH,
                x1: layout.origin_x + (pen + g.width + STROKE_R) * s + HALO_REACH,
                y0: layout.baseline - (1.0 + STROKE_R) * s - HALO_REACH,
                y1: layout.baseline + STROKE_R * s + HALO_REACH,
                first,
                end: segs.len(),
            });
        }
        pen += g.width + 2.0 * STROKE_R + TRACKING;
    }
    (segs, boxes)
}

fn arc_point(a: &Arc, deg: f32) -> Pt {
    let r = deg * PI / 180.0;
    [a.cx + a.rx * r.cos(), a.cy + a.ry * r.sin()]
}

fn to_units(layout: Layout, pen: f32, p0: Pt, p1: Pt) -> Seg {
    let s = layout.scale;
    Seg {
        x0: layout.origin_x + (pen + p0[0]) * s,
        y0: layout.baseline - p0[1] * s,
        x1: layout.origin_x + (pen + p1[0]) * s,
        y1: layout.baseline - p1[1] * s,
    }
}

fn fill_distance(dist: &mut [f32], fw: usize, fh: usize, segs: &[Seg], boxes: &[Bounds]) {
    for j in 0..fh {
        let y = (j as f32 + 0.5) * SAMPLE_STEP;
        for i in 0..fw {
            let x = (i as f32 + 0.5) * SAMPLE_STEP;
            let mut best = f32::INFINITY;
            for bx in boxes {
                if x < bx.x0 || x > bx.x1 || y < bx.y0 || y > bx.y1 {
                    continue;
                }
                for sg in &segs[bx.first..bx.end] {
                    best = best.min(seg_dist(x, y, sg));
                }
            }
            dist[j * fw + i] = best;
        }
    }
}

fn seg_len(s: &Seg) -> f32 {
    ((s.x1 - s.x0) * (s.x1 - s.x0) + (s.y1 - s.y0) * (s.y1 - s.y0)).sqrt()
}

fn seg_dist(px: f32, py: f32, s: &Seg) -> f32 {
    let dx = s.x1 - s.x0;
    let dy = s.y1 - s.y0;
    let l2 = dx * dx + dy * dy;
    let f = if l2 == 0.0 {
        0.0
    } else {
        (((px - s.x0) * dx + (py - s.y0) * dy) / l2).clamp(0.0, 1.0)
    };
    let qx = s.x0 + f * dx - px;
    let qy = s.y0 + f * dy - py;
    (qx * qx + qy * qy).sqrt()
}

fn sprite_alpha(nd: f32) -> f32 {
    if nd >= 1.0 {
        return 0.0;
    }
    if nd <= 0.35 {
        return 0.45 + (0.15 - 0.45) * (nd / 0.35);
    }
    0.15 * (1.0 - (nd - 0.35) / 0.65)
}

fn sharpen(cover: f32) -> f32 {
    smoothstep(((cover - 0.18) / 0.55).clamp(0.0, 1.0))
}

fn smoothstep(x: f32) -> f32 {
    x * x * (3.0 - 2.0 * x)
}

fn ease_in_out(x: f32) -> f32 {
    if x < 0.5 {
        4.0 * x * x * x
    } else {
        1.0 - (-2.0 * x + 2.0).powi(3) / 2.0
    }
}

fn hash3(a: u32, b: u32, c: u32) -> u32 {
    let mut h =
        a.wrapping_mul(0x9E37_79B1) ^ b.wrapping_mul(0x85EB_CA77) ^ c.wrapping_mul(0xC2B2_AE3D);
    h ^= h >> 15;
    h = h.wrapping_mul(0x2C1B_3C6D);
    h ^= h >> 12;
    h = h.wrapping_mul(0x297A_2D39);
    h ^= h >> 15;
    h
}

pub fn style_for(variant: Variant, cap: ColorCapability) -> SplashStyle {
    let mode = if variant == Variant::Monochrome {
        ColorMode::None
    } else {
        match cap {
            ColorCapability::None => ColorMode::None,
            ColorCapability::Basic16 => ColorMode::Basic16,
            ColorCapability::Extended256 => ColorMode::Extended256,
            ColorCapability::Truecolor => ColorMode::Truecolor,
        }
    };
    SplashStyle {
        mode,
        bg: if variant == Variant::Light {
            Background::Light
        } else {
            Background::Dark
        },
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Skip {
    NotATty,
    DisabledByEnv,
    DisabledByConfig,
    DumbTerminal,
    TooSmall,
}

#[derive(Debug, Clone, Copy)]
pub struct Gate {
    pub stdin_tty: bool,
    pub stdout_tty: bool,
    pub env_disabled: bool,
    pub config: Option<bool>,
    pub term_dumb: bool,
    pub size: Option<(u16, u16)>,
}

pub fn decide(g: Gate) -> Result<Layout, Skip> {
    if !g.stdin_tty || !g.stdout_tty {
        return Err(Skip::NotATty);
    }
    if g.env_disabled {
        return Err(Skip::DisabledByEnv);
    }
    if g.config == Some(false) {
        return Err(Skip::DisabledByConfig);
    }
    if g.term_dumb {
        return Err(Skip::DumbTerminal);
    }
    let (cols, rows) = g.size.ok_or(Skip::TooSmall)?;
    layout_for(cols, rows).ok_or(Skip::TooSmall)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn both_gradients_pass_through_the_accent() {
        assert_eq!(sample_gradient(&GRADIENT_DARK, 0.70), [168, 148, 246]);
        assert_eq!(sample_gradient(&GRADIENT_LIGHT, 0.70), [91, 70, 184]);
    }

    #[test]
    fn the_256_color_index_of_the_dark_accent_is_141() {
        assert_eq!(nearest256([168, 148, 246]), 141);
        assert_eq!(nearest256([91, 70, 184]), 61);
    }

    #[test]
    fn basic_tiers_step_through_magenta_and_never_use_blue_or_cyan() {
        assert_eq!(basic_tier(Background::Dark, 1), (true, Color::Magenta));
        assert_eq!(basic_tier(Background::Dark, 4), (false, Color::Magenta));
        assert_eq!(
            basic_tier(Background::Dark, 9),
            (false, Color::LightMagenta)
        );
        assert_eq!(basic_tier(Background::Dark, TIERS), (false, Color::White));
        assert_eq!(
            basic_tier(Background::Light, 1),
            (true, Color::LightMagenta)
        );
        assert_eq!(
            basic_tier(Background::Light, 4),
            (false, Color::LightMagenta)
        );
        assert_eq!(basic_tier(Background::Light, 7), (false, Color::Magenta));
        assert_eq!(basic_tier(Background::Light, TIERS), (false, Color::Black));
        for bg in [Background::Dark, Background::Light] {
            for tier in 0..=TIERS {
                let (_, color) = basic_tier(bg, tier);
                assert!(
                    !matches!(
                        color,
                        Color::Blue | Color::LightBlue | Color::Cyan | Color::LightCyan
                    ),
                    "{bg:?} tier {tier}: {color:?}"
                );
            }
        }
    }
}
