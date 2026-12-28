#
# OpenMPTCProuter MQTT client
#
# This is free software, licensed under the GNU General Public License v2.
# See /LICENSE for more information.
#

include $(TOPDIR)/rules.mk

PKG_NAME:=mqtt-client
PKG_VERSION:=1.0
PKG_RELEASE:=23

PKG_LICENSE:=GPL-2.0

include $(INCLUDE_DIR)/package.mk

define Package/$(PKG_NAME)
  SECTION:=OMR
  CATEGORY:=OpenMPTCProuter
  TITLE:=OpenMPTCProuter MQTT client
  DEPENDS:=+mosquitto-client-ssl +jsonfilter +curl +sqlite3-cli
  PKGARCH:=all
endef

define Package/$(PKG_NAME)/description
  MQTT client for OpenMPTCProuter. Reports device info, status and high
  frequency metrics to the VPS MQTT broker, subscribes to command topics
  from the admin backend and publishes acknowledgement messages.
endef

define Package/$(PKG_NAME)/conffiles
/etc/config/mqtt-client
endef

# 本包只有脚本, 无需编译
define Build/Compile
endef

define Package/$(PKG_NAME)/install
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/etc/config/mqtt-client $(1)/etc/config/mqtt-client
	$(INSTALL_DIR) $(1)/etc/uci-defaults
	$(INSTALL_BIN) ./files/etc/uci-defaults/99-mqtt-client-migrate $(1)/etc/uci-defaults/99-mqtt-client-migrate
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/etc/init.d/mqtt-client $(1)/etc/init.d/mqtt-client
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) ./files/usr/bin/mqtt-client $(1)/usr/bin/mqtt-client
	$(INSTALL_DIR) $(1)/usr/lib/mqtt-client/collectors.d
	# 采集器命名: <模块>-<类型>, 目录里同一模块的脚本相邻
	# 新增采集器脚本或 .example 模板无需逐项修改此处: 脚本以 0755 安装, .example 以 0644 安装
	$(INSTALL_BIN) $(filter-out %.example,$(wildcard ./files/usr/lib/mqtt-client/collectors.d/*)) $(1)/usr/lib/mqtt-client/collectors.d/
	$(INSTALL_DATA) $(wildcard ./files/usr/lib/mqtt-client/collectors.d/*.example) $(1)/usr/lib/mqtt-client/collectors.d/
	# 指令动作: 每个脚本对应一个 action, 新增指令只需新增脚本
	$(INSTALL_DIR) $(1)/usr/lib/mqtt-client/actions.d
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/actions.d/* $(1)/usr/lib/mqtt-client/actions.d/
	$(INSTALL_DIR) $(1)/etc/mosquitto/certs
endef

$(eval $(call BuildPackage,$(PKG_NAME)))
