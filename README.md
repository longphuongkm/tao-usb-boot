# Tạo USB Boot (macOS)

App tạo USB boot cho PC từ file ISO, chạy trên Mac Intel và Apple (macOS 13 trở lên).

## Cài đặt

Tải file `.dmg` ở mục Releases, kéo app vào Applications. Lần đầu mở bị chặn thì vào Cài đặt hệ thống > Quyền riêng tư & Bảo mật > Vẫn mở.

**Ghi USB sẽ xóa sạch ổ hoặc phân vùng được chọn.**

## Tính năng

- ISO Windows / WinPE: format FAT32 (MBR), chép file, chia `install.wim` lớn hơn 4 GB thành `install.swm`. Khởi động UEFI.
- ISO Linux hybrid và `.img`: ghi nguyên khối. macOS có thể hỏi mật khẩu.
- Bố cục kiểu Rufus: MBR/GPT, chỉ format (FAT32/ExFAT), nhãn và biểu tượng, xóa bằng số 0, kiểm tra khối hỏng, mã MD5/SHA, bỏ kiểm tra phần cứng của Windows 11.
- Ghi vào cả ổ (USB, SSD/HDD box) hoặc chỉ một phân vùng có sẵn. Có thể tạo 2 phân vùng: boot FAT32 vừa đủ + dữ liệu exFAT/NTFS.
- NTFS tạo bằng BootCampFormatter có sẵn trong macOS (cần mật khẩu quản trị).
- Nguồn .wim/.esd: bản lẻ cần thêm một ISO cài Windows để lấy phần khởi động; ESD của Microsoft thì tự đủ. ESD lớn hơn 4 GB được chuyển sang WIM rồi chia nhỏ.
- Chưa hỗ trợ: khởi động BIOS/Legacy cho ISO Windows, Windows 7.

Đóng gói `.dmg`: `./make_dmg.sh`. Dựng lại: `./build.sh` (cần Xcode). wimlib trong `tools` build bằng `configure --without-ntfs-3g --without-fuse --disable-shared --enable-static PKG_CONFIG=/usr/bin/true` cho từng chip rồi `lipo`.
Thử nghiệm chỉ ghi được ổ đĩa ảo, xem đầu file `Sources/main.swift`.

App kèm wimlib-imagex 1.14.5 (GPLv3 trở lên, https://wimlib.net), chạy như chương trình riêng. Mã nguồn đúng bản đó: `tools/wimlib-1.14.5.tar.gz`, giấy phép: `tools/wimlib-GPLv3.txt`.
