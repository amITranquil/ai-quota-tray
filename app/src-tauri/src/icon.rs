//! Draws the tray icon: a rounded, coloured badge with the remaining percentage.
//! Uses a tiny built-in 5x7 pixel font, so no font or image crates are needed.

use tauri::image::Image;

pub type Rgb = (u8, u8, u8);

pub const GREEN: Rgb = (46, 160, 67);
pub const AMBER: Rgb = (210, 153, 34);
pub const RED: Rgb = (218, 54, 51);
pub const GRAY: Rgb = (110, 118, 129);

pub fn level_color(remaining: f64) -> Rgb {
    if remaining > 50.0 {
        GREEN
    } else if remaining > 20.0 {
        AMBER
    } else {
        RED
    }
}

const SIZE: u32 = 32;
const SCALE: u32 = 2; // each font pixel becomes 2x2
const RADIUS: f32 = 7.0;

fn glyph(c: char) -> [u8; 7] {
    match c {
        '0' => [0b01110, 0b10001, 0b10011, 0b10101, 0b11001, 0b10001, 0b01110],
        '1' => [0b00100, 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110],
        '2' => [0b01110, 0b10001, 0b00001, 0b00010, 0b00100, 0b01000, 0b11111],
        '3' => [0b11110, 0b00001, 0b00001, 0b01110, 0b00001, 0b00001, 0b11110],
        '4' => [0b00010, 0b00110, 0b01010, 0b10010, 0b11111, 0b00010, 0b00010],
        '5' => [0b11111, 0b10000, 0b11110, 0b00001, 0b00001, 0b10001, 0b01110],
        '6' => [0b00110, 0b01000, 0b10000, 0b11110, 0b10001, 0b10001, 0b01110],
        '7' => [0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b01000, 0b01000],
        '8' => [0b01110, 0b10001, 0b10001, 0b01110, 0b10001, 0b10001, 0b01110],
        '9' => [0b01110, 0b10001, 0b10001, 0b01111, 0b00001, 0b00010, 0b01100],
        '?' => [0b01110, 0b10001, 0b00001, 0b00010, 0b00100, 0b00000, 0b00100],
        _ => [0b00000, 0b00000, 0b00000, 0b11111, 0b00000, 0b00000, 0b00000], // '-'
    }
}

/// Coverage (0..1) of pixel (x, y) inside the rounded square, for soft edges.
fn coverage(x: u32, y: u32) -> f32 {
    let (px, py) = (x as f32 + 0.5, y as f32 + 0.5);
    let max = SIZE as f32 - RADIUS;
    let cx = px.clamp(RADIUS, max);
    let cy = py.clamp(RADIUS, max);
    let d = ((px - cx).powi(2) + (py - cy).powi(2)).sqrt();
    (RADIUS - d + 0.5).clamp(0.0, 1.0)
}

pub fn render(text: &str, bg: Rgb) -> Image<'static> {
    let mut rgba = vec![0u8; (SIZE * SIZE * 4) as usize];
    for y in 0..SIZE {
        for x in 0..SIZE {
            let i = ((y * SIZE + x) * 4) as usize;
            rgba[i] = bg.0;
            rgba[i + 1] = bg.1;
            rgba[i + 2] = bg.2;
            rgba[i + 3] = (coverage(x, y) * 255.0) as u8;
        }
    }

    // Dark text on amber reads better than white.
    let fg: Rgb = if bg == AMBER { (24, 24, 24) } else { (255, 255, 255) };
    let chars: Vec<char> = text.chars().take(2).collect();
    let gap = SCALE;
    let w = chars.len() as u32 * 5 * SCALE + (chars.len() as u32).saturating_sub(1) * gap;
    let h = 7 * SCALE;
    let x0 = (SIZE - w) / 2;
    let y0 = (SIZE - h) / 2;

    for (n, c) in chars.iter().enumerate() {
        let gx = x0 + n as u32 * (5 * SCALE + gap);
        for (row, bits) in glyph(*c).iter().enumerate() {
            for col in 0..5u32 {
                if bits & (1 << (4 - col)) == 0 {
                    continue;
                }
                for dy in 0..SCALE {
                    for dx in 0..SCALE {
                        let (x, y) = (gx + col * SCALE + dx, y0 + row as u32 * SCALE + dy);
                        let i = ((y * SIZE + x) * 4) as usize;
                        rgba[i] = fg.0;
                        rgba[i + 1] = fg.1;
                        rgba[i + 2] = fg.2;
                        rgba[i + 3] = 255;
                    }
                }
            }
        }
    }
    Image::new_owned(rgba, SIZE, SIZE)
}
