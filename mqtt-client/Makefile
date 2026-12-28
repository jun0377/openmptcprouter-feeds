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
	# 核心采集器: 设备名称、版本信息、出口 IP、运行时长、工作模式, 默认启用
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/device-info $(1)/usr/lib/mqtt-client/collectors.d/device-info
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/version-info $(1)/usr/lib/mqtt-client/collectors.d/version-info
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/ip-status $(1)/usr/lib/mqtt-client/collectors.d/ip-status
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/uptime-status $(1)/usr/lib/mqtt-client/collectors.d/uptime-status
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/mode-status $(1)/usr/lib/mqtt-client/collectors.d/mode-status
	# 链路采集器: 每行一个实体, 发布到 mrs/<SN>/status/<kind>/<name>
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/sim-status $(1)/usr/lib/mqtt-client/collectors.d/sim-status
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/wan-status $(1)/usr/lib/mqtt-client/collectors.d/wan-status
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/lan-status $(1)/usr/lib/mqtt-client/collectors.d/lan-status
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/dhcp-status $(1)/usr/lib/mqtt-client/collectors.d/dhcp-status
	# 配置类采集器: 输出 retained settings, 内容未变化时客户端不重复发布
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/sim-settings $(1)/usr/lib/mqtt-client/collectors.d/sim-settings
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/wan-settings $(1)/usr/lib/mqtt-client/collectors.d/wan-settings
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/wifi-settings $(1)/usr/lib/mqtt-client/collectors.d/wifi-settings
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/mode-settings $(1)/usr/lib/mqtt-client/collectors.d/mode-settings
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/collectors.d/dhcp-settings $(1)/usr/lib/mqtt-client/collectors.d/dhcp-settings
	# 指令动作: 每个脚本对应一个 action, 新增指令只需新增脚本
	$(INSTALL_DIR) $(1)/usr/lib/mqtt-client/actions.d
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/actions.d/ping $(1)/usr/lib/mqtt-client/actions.d/ping
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/actions.d/reboot $(1)/usr/lib/mqtt-client/actions.d/reboot
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/actions.d/set_name $(1)/usr/lib/mqtt-client/actions.d/set_name
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/actions.d/set_mode $(1)/usr/lib/mqtt-client/actions.d/set_mode
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/actions.d/set_sim $(1)/usr/lib/mqtt-client/actions.d/set_sim
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/actions.d/set_wan $(1)/usr/lib/mqtt-client/actions.d/set_wan
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/actions.d/set_wifi $(1)/usr/lib/mqtt-client/actions.d/set_wifi
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/actions.d/set_dhcp $(1)/usr/lib/mqtt-client/actions.d/set_dhcp
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/actions.d/relayNet_set $(1)/usr/lib/mqtt-client/actions.d/relayNet_set
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/actions.d/portmap_set $(1)/usr/lib/mqtt-client/actions.d/portmap_set
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/actions.d/firmware_upgrade $(1)/usr/lib/mqtt-client/actions.d/firmware_upgrade
	$(INSTALL_BIN) ./files/usr/lib/mqtt-client/actions.d/announcement_set $(1)/usr/lib/mqtt-client/actions.d/announcement_set
	$(INSTALL_DATA) ./files/usr/lib/mqtt-client/collectors.d/*.example $(1)/usr/lib/mqtt-client/collectors.d/
	$(INSTALL_DIR) $(1)/etc/mosquitto/certs
endef

$(eval $(call BuildPackage,$(PKG_NAME)))
