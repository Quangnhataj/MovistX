# MovistX

Trình phát video 4K HDR nhẹ cho macOS Apple Silicon (M1/M2/M3/M4, macOS 14+), kết hợp giao diện tối giản kiểu Movist với lõi giải mã phần cứng `libmpv` + `VideoToolbox` và phụ đề song ngữ Anh → Việt đồng bộ tức thì (`0ms` pre-fetch).

## Tính năng chính

- **Giải mã phần cứng VideoToolbox 4K HEVC/10-bit** (`hwdec=auto`, `tone-mapping=hable`, `Display P3`), ăn ít RAM và mở luồng nhanh.
- **Phụ đề song ngữ EN + VI tự động (0ms lag)**:
  - Chữ trắng sắc nét không viền hộp, tự né thanh điều khiển khi tạm dừng, kéo thả 4 hướng bằng chuột (nháy đúp để về giữa).
  - Tự dịch phụ đề chữ sẵn trong video/MKV (`lookahead -1.5s` dịch trước khi nhân vật nói) hoặc file `.srt`/`.ass`/`.vtt` ngoài (gộp câu hoàn chỉnh, dịch trước 6 đoạn kế tiếp).
  - Tùy chỉnh chế độ (`EN + VI`, `Chỉ Tiếng Anh`, `Chỉ Tiếng Việt`) và độ trễ đồng bộ (`+0.3s` mặc định) trong tab **Phụ đề**.
- **Hỗ trợ stream Stremio nội bộ** (tự mở rộng băng thông & tự dọn cache khi thoát nếu có Stremio trên máy).

## Cài đặt cho máy bạn (Apple Silicon · macOS 14 trở lên)

1. Vào mục **Releases** ở cột phải GitHub và tải file **`MovistX-v1.3.1-AppleSilicon.dmg`** (hoặc `.zip`).
2. Mở `.dmg`, kéo **MovistX.app** vào thư mục **Applications**.
3. Do ứng dụng ký ad-hoc (không qua Apple Developer ID trả phí), lần đầu mở nếu macOS chặn Gatekeeper hãy mở **Terminal** chạy 1 lệnh:
   ```bash
   xattr -cr /Applications/MovistX.app
   ```
   Sau đó mở **MovistX** bình thường.

## Phím tắt nhanh

- `Space` / Click: Phát / Tạm dừng
- `←` / `→`: Tua ±10 giây
- `Enter` / `F` / Double-click: Toàn màn hình
- `Cmd+O` / `Cmd+U`: Mở file / Dán link stream
- `Cmd+Ctrl+V`: Ẩn/hiện phụ đề
- `,` / `.` / `/`: Chỉnh trễ phụ đề `-0.1s` / `+0.1s` / `0.0s`
- `Z` / `X` / `C`: Tốc độ `1.0×` / `-10%` / `+10%`
- `Cmd+T`: Luôn nổi trên cùng
