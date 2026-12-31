#
# OpenMPTCProuter tcp-probe client
#
# This is free software, licensed under the GNU General Public License v2.
# See /LICENSE for more information.
#

include $(TOPDIR)/rules.mk

PKG_NAME:=tcp-probe
PKG_VERSION:=1.0
PKG_RELEASE:=1

include $(INCLUDE_DIR)/package.mk

define Package/$(PKG_NAME)
  SECTION:=net
  CATEGORY:=Network
  TITLE:=tcp-probe link health probe client
  DEPENDS:=+libsqlite3
endef

define Package/$(PKG_NAME)/description
  Per-link persistent TCP probe client for OpenMPTCProuter.
endef

define Package/$(PKG_NAME)/conffiles
/etc/config/$(PKG_NAME)
endef

# 本模块源码在仓库内, 不下载, 直接从 src/ 拷贝到编译目录
define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
	$(CP) ./src/* $(PKG_BUILD_DIR)/
endef

define Build/Compile
	$(TARGET_CC) $(TARGET_CPPFLAGS) $(TARGET_CFLAGS) -I$(PKG_BUILD_DIR) \
		-o $(PKG_BUILD_DIR)/$(PKG_NAME) \
		$(PKG_BUILD_DIR)/main.c \
		$(TARGET_LDFLAGS) -lsqlite3
endef

define Package/$(PKG_NAME)/install
	$(INSTALL_DIR) $(1)/usr/sbin
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/$(PKG_NAME) $(1)/usr/sbin/$(PKG_NAME)
	$(INSTALL_DIR) $(1)/usr/share/tcp-probe
	$(INSTALL_BIN) ./files/usr/share/tcp-probe/gen-config.sh $(1)/usr/share/tcp-probe/gen-config.sh
	$(INSTALL_BIN) ./files/usr/share/tcp-probe/gen-default-config.sh $(1)/usr/share/tcp-probe/gen-default-config.sh
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/etc/init.d/$(PKG_NAME) $(1)/etc/init.d/$(PKG_NAME)
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/etc/config/$(PKG_NAME) $(1)/etc/config/$(PKG_NAME)
	$(INSTALL_DIR) $(1)/etc/hotplug.d/iface
	$(INSTALL_BIN) ./files/etc/hotplug.d/iface/90-$(PKG_NAME) $(1)/etc/hotplug.d/iface/90-$(PKG_NAME)
endef

$(eval $(call BuildPackage,$(PKG_NAME)))
