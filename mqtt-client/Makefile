#
# OpenMPTCProuter MQTT client
#
# This is free software, licensed under the GNU General Public License v2.
# See /LICENSE for more information.
#

include $(TOPDIR)/rules.mk

PKG_NAME:=mqtt-client
PKG_VERSION:=1.0
PKG_RELEASE:=3

PKG_LICENSE:=GPL-2.0

include $(INCLUDE_DIR)/package.mk

define Package/$(PKG_NAME)
  SECTION:=OMR
  CATEGORY:=OpenMPTCProuter
  TITLE:=OpenMPTCProuter MQTT client
  DEPENDS:=+mosquitto-client-ssl +jsonfilter +curl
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
	# 核心采集器: 设备名称、版本信息、出口 IP、运行时长、工作模式, 默认启用
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/info-device $(1)/usr/lib/mqtt-client/collectors.d/info-device
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/info-version $(1)/usr/lib/mqtt-client/collectors.d/info-version
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/status-ip $(1)/usr/lib/mqtt-client/collectors.d/status-ip
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/status-uptime $(1)/usr/lib/mqtt-client/collectors.d/status-uptime
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/status-mode $(1)/usr/lib/mqtt-client/collectors.d/status-mode
	# 配置类采集器: 输出 retained settings, 内容未变化时客户端不重复发布
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/settings-sim $(1)/usr/lib/mqtt-client/collectors.d/settings-sim
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/settings-wifi $(1)/usr/lib/mqtt-client/collectors.d/settings-wifi
	# 指令动作: 每个脚本对应一个 action, 新增指令只需新增脚本
	$(INSTALL_DIR) $(1)/usr/lib/mqtt-client/actions.d
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/actions.d/ping $(1)/usr/lib/mqtt-client/actions.d/ping
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/actions.d/reboot $(1)/usr/lib/mqtt-client/actions.d/reboot
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/actions.d/set_name $(1)/usr/lib/mqtt-client/actions.d/set_name
	# 示例模板以 0644 安装, 默认不执行; 去掉 .example 并 chmod +x 后生效
	$(INSTALL_DATA) ./files/usr/lib/mqtt-client/collectors.d/*.example $(1)/usr/lib/mqtt-client/collectors.d/
	$(INSTALL_DIR) $(1)/etc/mosquitto/certs
endef

$(eval $(call BuildPackage,$(PKG_NAME)))
