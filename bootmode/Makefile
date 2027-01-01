#
# Boot mode: boot-time SIM link quality probe and work mode selection
#
# This is free software, licensed under the GNU General Public License v2.
# See /LICENSE for more information.
#

include $(TOPDIR)/rules.mk

PKG_NAME:=bootmode
PKG_VERSION:=1.0
PKG_RELEASE:=1

include $(INCLUDE_DIR)/package.mk

define Package/$(PKG_NAME)
  SECTION:=OMR
  CATEGORY:=OpenMPTCProuter
  TITLE:=Boot mode probe and automatic work mode selection
  DEPENDS:=+oui-rpc-core +omr-tracker +tcp-probe
endef

define Package/$(PKG_NAME)/description
  Probe SIM4/SIM5 quality at boot and select load-balance or aggregate mode.
endef

define Package/$(PKG_NAME)/conffiles
/etc/config/$(PKG_NAME)
endef

define Build/Compile
endef

define Package/$(PKG_NAME)/install
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/etc/config/$(PKG_NAME) $(1)/etc/config/$(PKG_NAME)
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/etc/init.d/$(PKG_NAME) $(1)/etc/init.d/$(PKG_NAME)
	$(INSTALL_DIR) $(1)/usr/sbin
	$(INSTALL_BIN) ./files/usr/sbin/$(PKG_NAME) $(1)/usr/sbin/$(PKG_NAME)
	$(INSTALL_DIR) $(1)/usr/share/oui/rpc
	$(INSTALL_DATA) ./files/usr/share/oui/rpc/$(PKG_NAME).lua $(1)/usr/share/oui/rpc/$(PKG_NAME).lua
endef

$(eval $(call BuildPackage,$(PKG_NAME)))
