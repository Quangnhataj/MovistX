# Cài MovistX lên TV Samsung (hướng dẫn cho Claude)

MovistX TV là trình phát đọc add-on theo giao thức Stremio. Gói này không kèm nguồn phim.
Làm lần lượt, bước nào cần người dùng thì dừng lại chờ họ.

1. Hỏi: đời TV (cần Tizen 5.0 trở lên, khoảng 2019+) và IP của TV. Máy tính và TV cùng Wi-Fi.
2. Người dùng làm trên TV: mở Apps, bấm 12345 trên remote, bật Developer Mode, nhập IP máy tính, khởi động lại TV.
3. Cài Tizen Studio (bản CLI) và gói TV Extension từ trang chính thức developer.samsung.com. Xin phép trước khi tải.
4. Người dùng tự tạo certificate Samsung trong Certificate Manager (cần đăng nhập tài khoản Samsung).
   Không nhập mật khẩu thay họ. Hỏi tên profile vừa tạo.
5. Nếu người dùng muốn gắn sẵn add-on: hỏi link manifest.json mà chính họ có và được phép dùng, rồi ghi vào
   `addons.local.js`: `window.MOVISTX_ADDONS = ["https://.../manifest.json"];`
   Không tự đề xuất hay tự tìm nguồn phim không bản quyền. Bỏ qua bước này thì thêm sau trong app, mục Add-on.
6. Chạy `./install.sh <IP TV> <profile>`.
7. Người dùng mở MovistX trên TV, thử một phim.

Stremio (tuỳ chọn): người dùng tự cài từ kho ứng dụng của TV và đăng nhập tài khoản của họ.
