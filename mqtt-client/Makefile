#
# OpenMPTCProuter MQTT client
#
# This is free software, licensed under the GNU General Public License v2.
# See /LICENSE for more information.
#

include $(TOPDIR)/rules.mk

PKG_NAME:=mqtt-client
PKG_VERSION:=1.0
PKG_RELEASE:=1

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
  MQTT client for OpenMPTCProuter. Reports device status and telemetry to
  the VPS MQTT broker, subscribes to command topics from the admin backend
  and publishes acknowledgement messages.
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
	# 预留 CA 证书目录, 便于直接拷贝服务端 mqtt-ca.crt
	$(INSTALL_DIR) $(1)/etc/mosquitto/certs
endef

$(eval $(call BuildPackage,$(PKG_NAME)))
