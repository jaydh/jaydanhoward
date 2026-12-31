//! 3D satellite globe (Foster widget): WebGL2 earth, equator, pole axis and
//! one point per tracked satellite, colored by orbit band, with drag/zoom
//! camera, preset views and band filters. Positions come from the server's
//! SGP4 snapshots (`GET /api/satellites?v=2&i=N`, one point of the 24h grid,
//! polled once a second while on screen and running) and are interpolated
//! along each orbit between the two latest samples. Run/pause and speed are
//! this visitor's own: the widget picks the grid index it asks for.

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use wasm_bindgen::prelude::*;
use wasm_bindgen::JsCast;
use web_sys::{
    Element, HtmlCanvasElement, HtmlElement, WebGl2RenderingContext as Gl, WebGlBuffer,
    WebGlProgram,
};
use widget_common::*;

/// The server's file, so both ends share one definition of the format.
#[path = "../../../foster-server/src/satellite_wire.rs"]
#[allow(dead_code)] // the server's half
mod wire;
use wire::Snapshot;

const VERT: &str = r#"#version 300 es
in vec3 position;
in vec3 color;
out vec3 vColor;
uniform mat4 uModelViewMatrix;
uniform mat4 uProjectionMatrix;
uniform float u_point_size;
uniform vec2 u_offset;
void main() {
    vColor = color;
    gl_Position = uProjectionMatrix * uModelViewMatrix * vec4(position, 1.0);
    gl_Position.xy += u_offset * gl_Position.w;
    gl_PointSize = u_point_size;
}"#;

const FRAG: &str = r#"#version 300 es
precision highp float;
in vec3 vColor;
out vec4 fragColor;
void main() {
    fragColor = vec4(vColor, 1.0);
}"#;

const POLL_MS: i32 = 1000;
/// Points in the server's 24h grid (5-minute steps).
const GRID: usize = 288;
/// Grid steps per poll, slowest to fastest: 5, 10, 20 and 40 sim-minutes a
/// second. Past 40 a low orbit turns more than half way between samples and
/// no interpolation can follow it.
const SPEEDS: [usize; 4] = [1, 2, 4, 8];
const DEFAULT_SPEED: usize = 2;

fn speed_label(steps: usize) -> String {
    format!("{}m/s", steps * 5)
}
/// Interpolate only between samples at most this far apart in sim time
/// (the server's fastest speed is 40 sim-minutes a second). A bigger gap or
/// a step backwards (the 24h grid wrapping, a TLE refresh) snaps instead.
const MAX_SAMPLE_GAP_MS: f64 = 60.0 * 60_000.0;

/// Point `t` of the way from `a` to `b` along the arc between them: the
/// direction turns on a great circle and the radius blends linearly. A
/// straight line between two samples cuts through the globe, so points
/// dove in and out of it between polls.
fn arc_lerp(a: [f32; 3], b: [f32; 3], t: f32) -> [f32; 3] {
    let norm = |v: [f32; 3]| (v[0] * v[0] + v[1] * v[1] + v[2] * v[2]).sqrt();
    let (ra, rb) = (norm(a), norm(b));
    let linear = || std::array::from_fn(|k| a[k] + (b[k] - a[k]) * t);
    if ra < 1e-6 || rb < 1e-6 {
        return linear();
    }
    let cos = ((a[0] * b[0] + a[1] * b[1] + a[2] * b[2]) / (ra * rb)).clamp(-1.0, 1.0);
    let omega = cos.acos();
    if omega < 1e-3 || omega > std::f32::consts::PI - 1e-3 {
        return linear();
    }
    let (wa, wb) = (
        ((1.0 - t) * omega).sin() / omega.sin(),
        (t * omega).sin() / omega.sin(),
    );
    let r = ra + (rb - ra) * t;
    std::array::from_fn(|k| (wa * a[k] / ra + wb * b[k] / rb) * r)
}

fn color(band: u8, astranis: bool) -> [f32; 3] {
    if astranis {
        return [0.0, 0.86, 0.71];
    }
    match band {
        0 => [0.3, 0.8, 1.0],
        1 => [0.5, 1.0, 0.5],
        2 => [1.0, 0.8, 0.2],
        3 => [1.0, 0.5, 0.2],
        4 => [1.0, 0.3, 0.3],
        _ => [0.8, 0.6, 1.0],
    }
}

fn perspective(fov_deg: f32, aspect: f32, near: f32, far: f32) -> [f32; 16] {
    let f = 1.0 / (fov_deg.to_radians() / 2.0).tan();
    let nf = 1.0 / (near - far);
    [
        f / aspect,
        0.,
        0.,
        0.,
        0.,
        f,
        0.,
        0.,
        0.,
        0.,
        (far + near) * nf,
        -1.,
        0.,
        0.,
        2. * far * near * nf,
        0.,
    ]
}

fn look_at(eye: [f32; 3]) -> [f32; 16] {
    let norm = |v: [f32; 3]| {
        let l = (v[0] * v[0] + v[1] * v[1] + v[2] * v[2]).sqrt();
        [v[0] / l, v[1] / l, v[2] / l]
    };
    let cross = |a: [f32; 3], b: [f32; 3]| {
        [
            a[1] * b[2] - a[2] * b[1],
            a[2] * b[0] - a[0] * b[2],
            a[0] * b[1] - a[1] * b[0],
        ]
    };
    let dot = |a: [f32; 3], b: [f32; 3]| a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
    let z = norm(eye); // center is the origin
    let x = norm(cross([0., 1., 0.], z));
    let y = cross(z, x);
    [
        x[0],
        y[0],
        z[0],
        0.,
        x[1],
        y[1],
        z[1],
        0.,
        x[2],
        y[2],
        z[2],
        0.,
        -dot(x, eye),
        -dot(y, eye),
        -dot(z, eye),
        1.,
    ]
}

/// WebGL lines are one backing pixel wide (`lineWidth` is ignored almost
/// everywhere), so a line `scale` pixels wide is drawn as passes shifted by at
/// most a pixel: these offsets, in backing pixels, on each axis.
fn line_offsets(scale: f32) -> Vec<f32> {
    let passes = scale.ceil().max(1.0) as u32;
    if passes == 1 {
        return vec![0.0];
    }
    let spread = scale - 1.0;
    (0..passes)
        .map(|i| spread * (i as f32 / (passes - 1) as f32 - 0.5))
        .collect()
}

struct Renderer {
    gl: Gl,
    prog: WebGlProgram,
    earth: (WebGlBuffer, WebGlBuffer, i32),
    equator: (WebGlBuffer, i32),
    pole_axis: WebGlBuffer,
    pole_tips: WebGlBuffer,
    sats: WebGlBuffer,
    astranis: WebGlBuffer,
    counts: (i32, i32),
    cam_h: f32,
    cam_v: f32,
    distance: f32,
    auto_rotate: bool,
}

fn static_buffer(gl: &Gl, target: u32, data: &js_sys::Object) -> Result<WebGlBuffer, String> {
    let b = gl.create_buffer().ok_or("createBuffer failed")?;
    gl.bind_buffer(target, Some(&b));
    gl.buffer_data_with_array_buffer_view(target, data, Gl::STATIC_DRAW);
    Ok(b)
}

impl Renderer {
    fn new(canvas: &HtmlCanvasElement) -> Result<Self, String> {
        let gl = webgl2(canvas)?;
        let prog = link_program(&gl, VERT, FRAG)?;
        gl.enable(Gl::DEPTH_TEST);
        gl.clear_color(0.0, 0.0, 0.0, 1.0);

        // Earth: 32x32 UV sphere, blue shaded by latitude.
        let (lat_b, lon_b) = (32u16, 32u16);
        let mut verts = Vec::new();
        for lat in 0..=lat_b {
            let theta = lat as f32 * std::f32::consts::PI / lat_b as f32;
            for lon in 0..=lon_b {
                let phi = lon as f32 * 2.0 * std::f32::consts::PI / lon_b as f32;
                let (x, y, z) = (
                    phi.cos() * theta.sin(),
                    theta.cos(),
                    phi.sin() * theta.sin(),
                );
                verts.extend([
                    x,
                    y,
                    z,
                    0.2 + 0.3 * (y + 1.0) / 2.0,
                    0.4 + 0.3 * (y + 1.0) / 2.0,
                    0.8,
                ]);
            }
        }
        let mut idx: Vec<u16> = Vec::new();
        for lat in 0..lat_b {
            for lon in 0..lon_b {
                let first = lat * (lon_b + 1) + lon;
                let second = first + lon_b + 1;
                idx.extend([first, second, first + 1, second, second + 1, first + 1]);
            }
        }
        let earth = (
            static_buffer(
                &gl,
                Gl::ARRAY_BUFFER,
                &js_sys::Float32Array::from(&verts[..]),
            )?,
            static_buffer(
                &gl,
                Gl::ELEMENT_ARRAY_BUFFER,
                &js_sys::Uint16Array::from(&idx[..]),
            )?,
            idx.len() as i32,
        );

        let segments = 128;
        let equator: Vec<f32> = (0..=segments)
            .flat_map(|i| {
                let a = i as f32 / segments as f32 * 2.0 * std::f32::consts::PI;
                [1.01 * a.cos(), 0.0, 1.01 * a.sin(), 1.0, 0.9, 0.2]
            })
            .collect();
        let equator = (
            static_buffer(
                &gl,
                Gl::ARRAY_BUFFER,
                &js_sys::Float32Array::from(&equator[..]),
            )?,
            segments + 1,
        );
        let pole_axis: [f32; 18] = [
            0., -1.2, 0., 1., 0.45, 0.1, 0., 0., 0., 0.6, 0.6, 0.6, 0., 1.2, 0., 1., 1., 1.,
        ];
        let pole_tips: [f32; 12] = [0., 1.25, 0., 1., 1., 1., 0., -1.25, 0., 1., 0.45, 0.1];
        Ok(Self {
            pole_axis: static_buffer(
                &gl,
                Gl::ARRAY_BUFFER,
                &js_sys::Float32Array::from(&pole_axis[..]),
            )?,
            pole_tips: static_buffer(
                &gl,
                Gl::ARRAY_BUFFER,
                &js_sys::Float32Array::from(&pole_tips[..]),
            )?,
            sats: gl.create_buffer().ok_or("createBuffer failed")?,
            astranis: gl.create_buffer().ok_or("createBuffer failed")?,
            counts: (0, 0),
            gl,
            prog,
            earth,
            equator,
            cam_h: 0.0,
            cam_v: 0.5,
            distance: 18.0,
            auto_rotate: true,
        })
    }

    fn adjust_zoom(&mut self, delta: f32) {
        self.distance = (self.distance - delta * self.distance * 0.1).clamp(1.5, 50.0);
    }

    fn rotate(&mut self, dx: f32, dy: f32) {
        self.auto_rotate = false;
        self.cam_h += dx * 0.01;
        self.cam_v = (self.cam_v - dy * 0.01).clamp(-1.5, 1.5);
    }

    fn preset(&mut self, name: &str) {
        self.auto_rotate = false;
        let half_pi = std::f32::consts::FRAC_PI_2;
        let v = match name {
            "equator" => 0.0,
            "north" => half_pi - 0.1,
            "south" => -(half_pi - 0.1),
            "oblique" => 0.5,
            _ => return,
        };
        self.cam_h = 0.0;
        self.cam_v = v;
    }

    fn set_satellites(&mut self, sats: &[f32], astranis: &[f32]) {
        for (buf, data) in [(&self.sats, sats), (&self.astranis, astranis)] {
            if !data.is_empty() {
                self.gl.bind_buffer(Gl::ARRAY_BUFFER, Some(buf));
                self.gl.buffer_data_with_array_buffer_view(
                    Gl::ARRAY_BUFFER,
                    &js_sys::Float32Array::from(data),
                    Gl::DYNAMIC_DRAW,
                );
            }
        }
        self.counts = ((sats.len() / 6) as i32, (astranis.len() / 6) as i32);
    }

    fn render(&mut self, size: &CanvasSize) {
        let gl = &self.gl;
        gl.viewport(0, 0, size.width, size.height);
        gl.clear(Gl::COLOR_BUFFER_BIT | Gl::DEPTH_BUFFER_BIT);
        gl.use_program(Some(&self.prog));
        if self.auto_rotate {
            self.cam_h += 0.002;
        }
        let d = self.distance;
        let eye = [
            d * self.cam_h.cos() * self.cam_v.cos(),
            d * self.cam_v.sin(),
            d * self.cam_h.sin() * self.cam_v.cos(),
        ];
        let u = |n: &str| gl.get_uniform_location(&self.prog, n);
        gl.uniform_matrix4fv_with_f32_array(
            u("uProjectionMatrix").as_ref(),
            false,
            &perspective(45.0, size.width as f32 / size.height as f32, 0.1, 100.0),
        );
        gl.uniform_matrix4fv_with_f32_array(u("uModelViewMatrix").as_ref(), false, &look_at(eye));
        let point_size = u("u_point_size");
        let offset = u("u_offset");
        gl.uniform2f(offset.as_ref(), 0.0, 0.0);
        let pos_loc = gl.get_attrib_location(&self.prog, "position") as u32;
        let col_loc = gl.get_attrib_location(&self.prog, "color") as u32;
        let bind = |buf: &WebGlBuffer| {
            gl.bind_buffer(Gl::ARRAY_BUFFER, Some(buf));
            gl.vertex_attrib_pointer_with_i32(pos_loc, 3, Gl::FLOAT, false, 24, 0);
            gl.enable_vertex_attrib_array(pos_loc);
            gl.vertex_attrib_pointer_with_i32(col_loc, 3, Gl::FLOAT, false, 24, 12);
            gl.enable_vertex_attrib_array(col_loc);
        };

        bind(&self.earth.0);
        gl.bind_buffer(Gl::ELEMENT_ARRAY_BUFFER, Some(&self.earth.1));
        gl.draw_elements_with_i32(Gl::TRIANGLES, self.earth.2, Gl::UNSIGNED_SHORT, 0);
        let offsets = line_offsets(size.scale);
        for (buf, vertices) in [(&self.equator.0, self.equator.1), (&self.pole_axis, 3)] {
            bind(buf);
            for &dx in &offsets {
                for &dy in &offsets {
                    gl.uniform2f(
                        offset.as_ref(),
                        2.0 * dx / size.width as f32,
                        2.0 * dy / size.height as f32,
                    );
                    gl.draw_arrays(Gl::LINE_STRIP, 0, vertices);
                }
            }
        }
        gl.uniform2f(offset.as_ref(), 0.0, 0.0);
        // Point sizes are in CSS pixels, scaled to backing pixels.
        gl.uniform1f(point_size.as_ref(), 8.0 * size.scale);
        bind(&self.pole_tips);
        gl.draw_arrays(Gl::POINTS, 0, 2);
        if self.counts.0 > 0 {
            gl.uniform1f(point_size.as_ref(), 2.0 * size.scale);
            bind(&self.sats);
            gl.draw_arrays(Gl::POINTS, 0, self.counts.0);
        }
        if self.counts.1 > 0 {
            gl.uniform1f(point_size.as_ref(), 5.0 * size.scale);
            bind(&self.astranis);
            gl.draw_arrays(Gl::POINTS, 0, self.counts.1);
        }
    }
}

struct Samples {
    prev: Option<(Snapshot, f64)>,
    curr: Option<(Snapshot, f64)>,
}

fn now() -> f64 {
    window().performance().map(|p| p.now()).unwrap_or(0.0)
}

async fn fetch_snapshot(index: usize) -> Result<Snapshot, JsValue> {
    // Never through the HTTP cache: mid-rollout an old replica answers with
    // JSON marked cacheable for a day.
    let init = web_sys::RequestInit::new();
    init.set_cache(web_sys::RequestCache::NoStore);
    let resp: web_sys::Response = wasm_bindgen_futures::JsFuture::from(
        window().fetch_with_str_and_init(&format!("/api/satellites?v=2&i={index}"), &init),
    )
    .await?
    .dyn_into()?;
    let buffer = wasm_bindgen_futures::JsFuture::from(resp.array_buffer()?).await?;
    wire::decode(&js_sys::Uint8Array::new(&buffer).to_vec())
        .ok_or_else(|| JsValue::from_str("not a satellite snapshot"))
}

/// Repeat `f` while a button is held (after 200ms, every 50ms); a plain
/// click runs it once.
fn hold_repeat(button: &Element, f: Rc<dyn Fn()>) {
    let timers: Rc<Cell<(i32, i32)>> = Rc::new(Cell::new((0, 0)));
    let clear = {
        let timers = timers.clone();
        Rc::new(move || {
            let (t, i) = timers.replace((0, 0));
            window().clear_timeout_with_handle(t);
            window().clear_interval_with_handle(i);
        })
    };
    {
        let f = f.clone();
        on(button, "click", move |_: web_sys::Event| f());
    }
    {
        let (clear, timers) = (clear.clone(), timers.clone());
        on(button, "mousedown", move |_: web_sys::Event| {
            clear();
            let (f, timers2) = (f.clone(), timers.clone());
            let start = Closure::once_into_js(move || {
                let tick = Closure::<dyn FnMut()>::new(move || f());
                let id = window()
                    .set_interval_with_callback_and_timeout_and_arguments_0(
                        tick.as_ref().unchecked_ref(),
                        50,
                    )
                    .unwrap();
                tick.forget();
                timers2.set((0, id));
            });
            let id = window()
                .set_timeout_with_callback_and_timeout_and_arguments_0(start.unchecked_ref(), 200)
                .unwrap();
            timers.set((id, 0));
        });
    }
    for ev in ["mouseup", "mouseleave"] {
        let clear = clear.clone();
        on(button, ev, move |_: web_sys::Event| clear());
    }
}

/// Called by Foster with the `.sat-canvas-wrap` element.
#[wasm_bindgen]
pub fn mount(_el: Element) {
    let canvas: HtmlCanvasElement = by_id("sat-canvas");
    let root: Element = canvas
        .closest(".sat-box")
        .ok()
        .flatten()
        .unwrap_or_else(|| canvas.clone().into());
    let renderer = match Renderer::new(&canvas) {
        Ok(r) => Rc::new(RefCell::new(r)),
        Err(e) => {
            web_sys::console::error_1(&format!("satellites WebGL init: {e}").into());
            return;
        }
    };

    // Drag to rotate.
    let drag: Rc<Cell<Option<(i32, i32)>>> = Rc::new(Cell::new(None));
    {
        let drag = drag.clone();
        on(&canvas, "mousedown", move |e: web_sys::MouseEvent| {
            drag.set(Some((e.client_x(), e.client_y())))
        });
    }
    {
        let (drag, r) = (drag.clone(), renderer.clone());
        on(&canvas, "mousemove", move |e: web_sys::MouseEvent| {
            let Some((lx, ly)) = drag.get() else { return };
            r.borrow_mut()
                .rotate((e.client_x() - lx) as f32, (e.client_y() - ly) as f32);
            drag.set(Some((e.client_x(), e.client_y())));
        });
    }
    {
        let drag = drag.clone();
        on(&window(), "mouseup", move |_: web_sys::Event| {
            drag.set(None)
        });
    }
    {
        let drag = drag.clone();
        on(&canvas, "mouseleave", move |_: web_sys::Event| {
            drag.set(None)
        });
    }

    {
        let r = renderer.clone();
        hold_repeat(
            &by_id("sat-zoom-in"),
            Rc::new(move || r.borrow_mut().adjust_zoom(1.0)),
        );
    }
    {
        let r = renderer.clone();
        hold_repeat(
            &by_id("sat-zoom-out"),
            Rc::new(move || r.borrow_mut().adjust_zoom(-1.0)),
        );
    }
    let presets = document()
        .query_selector_all(".sat-controls-preset button[data-preset]")
        .unwrap();
    for i in 0..presets.length() {
        let btn: HtmlElement = presets.item(i).unwrap().unchecked_into();
        let (r, name) = (
            renderer.clone(),
            btn.dataset().get("preset").unwrap_or_default(),
        );
        on(&btn, "click", move |_: web_sys::Event| {
            r.borrow_mut().preset(&name)
        });
    }

    // Orbit-band filter + Astranis toggle (per-visitor view state).
    let band_mask = Rc::new(Cell::new(0b0011_1111u32));
    let show_astranis = Rc::new(Cell::new(true));
    let filters = document().query_selector_all(".sat-filter").unwrap();
    for i in 0..filters.length() {
        let btn: HtmlElement = filters.item(i).unwrap().unchecked_into();
        let band = btn.dataset().get("band").unwrap_or_default();
        let (mask, astr, r, b) = (
            band_mask.clone(),
            show_astranis.clone(),
            renderer.clone(),
            btn.clone(),
        );
        on(&btn, "click", move |_: web_sys::Event| {
            if band == "astranis" {
                astr.set(!astr.get());
                let _ = b.class_list().toggle_with_force("off", !astr.get());
                r.borrow_mut().distance = if astr.get() { 18.0 } else { 4.0 };
            } else if let Ok(n) = band.parse::<u32>() {
                mask.set(mask.get() ^ (1 << n));
                let _ = b
                    .class_list()
                    .toggle_with_force("off", mask.get() & (1 << n) == 0);
            }
        });
    }

    let visible = Rc::new(Cell::new(false));
    {
        let visible = visible.clone();
        on_visibility(&root, move |v| visible.set(v));
    }

    // Playback: this visitor's own. Start where the wall clock puts the
    // default speed, so a first look lands somewhere in the day.
    let running = Rc::new(Cell::new(true));
    let paused_at: Rc<Cell<Option<f64>>> = Rc::new(Cell::new(None));
    let speed = Rc::new(Cell::new(DEFAULT_SPEED));
    let index = Rc::new(Cell::new(
        ((js_sys::Date::now() / 1000.0) as usize).wrapping_mul(SPEEDS[DEFAULT_SPEED]) % GRID,
    ));
    {
        let (running, paused_at) = (running.clone(), paused_at.clone());
        on::<web_sys::MouseEvent>(&by_id::<Element>("sat-run"), "click", move |_| {
            let run = !running.get();
            running.set(run);
            paused_at.set(if run { None } else { Some(now()) });
            by_id::<HtmlElement>("sat-run").set_text_content(Some(if run {
                "Pause"
            } else {
                "Run"
            }));
        });
    }
    for (id, delta) in [("sat-speed-down", -1i32), ("sat-speed-up", 1)] {
        let speed = speed.clone();
        on::<web_sys::MouseEvent>(&by_id::<Element>(id), "click", move |_| {
            let next = (speed.get() as i32 + delta).clamp(0, SPEEDS.len() as i32 - 1) as usize;
            speed.set(next);
            by_id::<HtmlElement>("sat-speed-label")
                .set_text_content(Some(&speed_label(SPEEDS[next])));
        });
    }
    by_id::<HtmlElement>("sat-speed-label")
        .set_text_content(Some(&speed_label(SPEEDS[DEFAULT_SPEED])));

    // Poll while on screen and running, one grid step group per second.
    let samples = Rc::new(RefCell::new(Samples {
        prev: None,
        curr: None,
    }));
    {
        let (samples, visible) = (samples.clone(), visible.clone());
        let (running, speed, index) = (running.clone(), speed.clone(), index.clone());
        let first = Cell::new(true);
        let poll = Closure::<dyn FnMut()>::new(move || {
            if !visible.get() {
                return; // off screen: skip the fetch
            }
            if first.get() {
                first.set(false); // fetch where we are before moving on
            } else if running.get() {
                index.set((index.get() + SPEEDS[speed.get()]) % GRID);
            } else if samples.borrow().curr.is_some() {
                return; // paused: keep the last snapshot
            }
            let samples = samples.clone();
            let at = index.get();
            wasm_bindgen_futures::spawn_local(async move {
                match fetch_snapshot(at).await {
                    Ok(snap) if !snap.sats.is_empty() => {
                        by_id::<HtmlElement>("sat-count")
                            .set_text_content(Some(&snap.sats.len().to_string()));
                        let mins = (snap.time_ms / 60_000.0).floor() as i64 % 1440;
                        by_id::<HtmlElement>("sat-time").set_text_content(Some(&format!(
                            "{:02}:{:02}",
                            mins / 60,
                            mins % 60
                        )));
                        let mut s = samples.borrow_mut();
                        s.prev = s.curr.take();
                        s.curr = Some((snap, now()));
                    }
                    Ok(_) => {}
                    Err(e) => {
                        web_sys::console::error_2(&"Failed to poll satellite positions".into(), &e)
                    }
                }
            });
        });
        let f: &js_sys::Function = poll.as_ref().unchecked_ref();
        let _ = f.call0(&JsValue::NULL);
        window()
            .set_interval_with_callback_and_timeout_and_arguments_0(f, POLL_MS)
            .unwrap();
        poll.forget();
    }

    let (mut sats, mut astranis): (Vec<f32>, Vec<f32>) = (Vec::new(), Vec::new());
    animate(move |_| {
        if !visible.get() {
            return 250;
        }
        let s = samples.borrow();
        // Paused: hold the frame shown at the moment of pausing.
        let t_now = paused_at.get().unwrap_or_else(now);
        if let Some((curr, curr_at)) = &s.curr {
            // Interpolate along each orbit between the two latest samples
            // (same satellite order), extrapolating up to 30% past the latest.
            let lerp = s
                .prev
                .as_ref()
                .filter(|(p, _)| {
                    let gap = curr.time_ms - p.time_ms;
                    p.sats.len() == curr.sats.len() && gap > 0.0 && gap <= MAX_SAMPLE_GAP_MS
                })
                .map(|(p, p_at)| {
                    let span = if curr_at - p_at > 0.0 {
                        curr_at - p_at
                    } else {
                        POLL_MS as f64
                    };
                    (p, ((t_now - curr_at) / span).min(1.3) as f32)
                });
            sats.clear();
            astranis.clear();
            let (mask, show_a) = (band_mask.get(), show_astranis.get());
            for (i, b) in curr.sats.iter().enumerate() {
                if (b.astranis && !show_a) || (!b.astranis && (mask >> b.band) & 1 == 0) {
                    continue;
                }
                let [x, y, z] = match lerp {
                    Some((p, t)) => arc_lerp(p.sats[i].pos, b.pos, t),
                    None => b.pos,
                };
                let c = color(b.band, b.astranis);
                (if b.astranis { &mut astranis } else { &mut sats })
                    .extend([x, y, z, c[0], c[1], c[2]]);
            }
            renderer.borrow_mut().set_satellites(&sats, &astranis);
        }
        renderer.borrow_mut().render(&fit_canvas(&canvas));
        0
    });
}

#[cfg(test)]
mod tests {
    use super::arc_lerp;

    #[test]
    fn arc_lerp_stays_on_the_orbit() {
        // A quarter orbit at radius 2: the midpoint keeps radius 2 (a
        // straight line would dip to 1.41, inside a unit globe's shell).
        let m = arc_lerp([2.0, 0.0, 0.0], [0.0, 2.0, 0.0], 0.5);
        let r = (m[0] * m[0] + m[1] * m[1] + m[2] * m[2]).sqrt();
        assert!((r - 2.0).abs() < 1e-4, "{r}");
        assert!((m[0] - m[1]).abs() < 1e-4);
        assert_eq!(
            arc_lerp([1.0, 0.0, 0.0], [0.0, 1.0, 0.0], 0.0),
            [1.0, 0.0, 0.0]
        );
        // Radius blends between samples.
        let h = arc_lerp([1.0, 0.0, 0.0], [0.0, 3.0, 0.0], 0.5);
        assert!(((h[0] * h[0] + h[1] * h[1]).sqrt() - 2.0).abs() < 1e-4);
    }
}
