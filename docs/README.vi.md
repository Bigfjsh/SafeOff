# SafeOff cho TrimUI Brick Pro

**[Tải SafeOff 0.8 RC8 cho StockOS (.zip)](https://github.com/Bigfjsh/SafeOff/releases/download/v0.8-cp06-rc8/SafeOff-StockOS-0.8-CP06-RC8.zip)** · [English](../README.md) · [Ghi chú phát hành](https://github.com/Bigfjsh/SafeOff/releases/tag/v0.8-cp06-rc8)

Dành cho **TrimUI Brick Pro TG4040**, StockOS **1.1.1**. SafeOff cho biết biện pháp bảo vệ nào đang hoạt động, lưu bằng chứng sau sự cố, kiểm tra thẻ và hỗ trợ tắt máy an toàn. Hiệu quả giảm tần suất reboot vẫn cần theo dõi trong sử dụng thực tế.

<img src="protected.png" alt="Giao diện mẫu khi cả hai biện pháp đã bật" width="720">

## Cài lần đầu

1. Tải **SafeOff-StockOS-0.8-CP06-RC8.zip** bằng liên kết phía trên. Mục **Code → Download ZIP** dành cho người cần mã nguồn.
2. Giải nén trên PC. Tắt Brick an toàn trước khi tháo thẻ, cắm thẻ vào PC và sao lưu dữ liệu.
3. Chép nguyên thư mục `Apps/BrickPro-IRQ-Split` vào `Apps` trên thẻ. Chép tệp `System/starts/BrickProIRQReport.sh` vào thư mục `System/starts` trên thẻ. Giữ các ứng dụng và script khác của bạn.
4. Ngắt thẻ an toàn trên PC. Cắm thẻ vào Brick khi máy đang tắt. Khởi động và mở **Apps → SafeOff**.
5. Dùng D-pad để di chuyển, **A** để chọn và **B** để quay lại. Bật công tắc **Maximum Protection** rồi kiểm tra dòng **2 of 2 safeguards active**. Đổi tab chỉ chuyển màn hình xem.

## Sử dụng

| Mục | Cách dùng |
| --- | --- |
| Maximum Protection | Yêu cầu bật cả IRQ Split và Console Guard. Xem trạng thái thực tế ngay dưới công tắc. |
| Custom Protection | Chọn từng biện pháp. Khi Maximum đang bật, thay đổi tại Custom được lưu để áp dụng khi bạn chuyển chế độ. |
| SD Card Health | Mở app để kiểm tra nhanh. Bấm A vào chi tiết, bấm A lần nữa để quét bảng FAT32. B hủy quét. |
| Reboot History | Xem lịch sử, thời điểm phát hiện và căn cứ phân loại. Báo cáo nằm trong thư mục `reboot-logs/` của app. |
| Safe Shutdown | Chờ kiểm tra kết nối và lưu trữ. Nếu bị chặn, hoàn tất truyền dữ liệu và xử lý lý do trên màn hình trước khi thử lại. |
| SFTPGo | Bật hoặc tắt dịch vụ chia sẻ tệp đã cài sẵn, độc lập với chế độ bảo vệ. |

<p align="center">
<img src="sd-quick.png" width="48%" alt="Ví dụ kiểm tra nhanh thẻ nhớ">
<img src="confirm.png" width="48%" alt="Ví dụ màn hình kiểm tra tắt máy">
</p>

Các ảnh minh họa dùng trạng thái mẫu. **Drift** cho biết giá trị đã thay đổi, **External** cho biết cài đặt do bên khác quản lý và **Unknown** cho biết chưa thể xác minh. Sau khi máy thức, SafeOff chỉ thử phục hồi khi có đủ bằng chứng và app đang mở hoặc được mở lại.

**No warnings** nghĩa là chưa thấy cảnh báo trong dữ liệu đã đọc. Kiểm tra thẻ chỉ đọc. Muốn kiểm tra đầy đủ hoặc sửa hệ thống tệp, hãy sao lưu và dùng PC. Cảnh báo thẻ bẩn chưa đủ để kết luận nguyên nhân reboot.

Khi khởi động, script áp dụng cấu hình đã lưu rồi thoát. Lịch sử được tổng hợp lúc mở SafeOff. Nhiều lần khởi động liên tiếp giữa hai lần mở app có thể khiến báo cáo thiếu dữ liệu. Hãy xóa thông tin nhận diện thiết bị trước khi chia sẻ log.

## Cập nhật và quay lại bản cũ

Đóng SafeOff. Sao lưu toàn bộ thư mục app và `System/starts/BrickProIRQReport.sh` trên PC. Chép nội dung bản mới vào thư mục app **đang dùng**, kể cả khi bạn đã đổi tên nó thành `SafeOff`. Chỉ giữ một bản trên thẻ. Giữ `protection-settings.txt`, `reboot-logs/`, icon và cấu hình tùy chỉnh. Nếu đã đổi tên launcher, chép nội dung launcher mới theo tên đang cấu hình. Cập nhật script khởi động cùng phiên bản.

Để quay về RC7, dùng bản sao lưu khôi phục các tệp chương trình và script khởi động đi kèm, giữ cài đặt và báo cáo hiện tại.

## Phát triển bản riêng

Bạn có thể fork, sửa, chia sẻ và dùng thương mại theo [giấy phép MIT](../LICENSE). Giữ thông báo bản quyền và giấy phép khi phân phối. [Phông DejaVu](../BrickPro-IRQ-Split/DejaVu-LICENSE.txt) có điều khoản riêng.

[Hướng dẫn build và kiểm thử](../BUILD.md) · [Báo lỗi](https://github.com/Bigfjsh/SafeOff/issues)
