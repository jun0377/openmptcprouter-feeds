#
# mptcp-endpoint: aggregate-mode MPTCP endpoint link health manager
#
# This is free software, licensed under the GNU General Public License v2.
# See /LICENSE for more information.
#

include $(TOPDIR)/rules.mk

PKG_NAME:=mptcp-endpoint
PKG_VERSION:=1.0
PKG_RELEASE:=1

include $(INCLUDE_DIR)/package.mk

define Package/$(PKG_NAME)
  SECTION:=OMR
  CATEGORY:=OpenMPTCProuter
  TITLE:=Aggregate-mode MPTCP endpoint link health manager
  DEPENDS:=+lua +lua-cjson +tcp-probe +oui-rpc-core
endef

define Package/$(PKG_NAME)/description
  Monitor tcp-probe status in aggregate mode and keep unhealthy links out of
  MPTCP primary paths while retaining backups and at least two healthy SIMs.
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
	$(INSTALL_DIR) $(1)/usr/lib/mptcp-endpoint
	$(INSTALL_DATA) ./files/usr/lib/mptcp-endpoint/helper.sh $(1)/usr/lib/mptcp-endpoint/helper.sh
	$(INSTALL_DIR) $(1)/usr/share/oui/rpc
	$(INSTALL_DATA) ./files/usr/share/oui/rpc/mptcp_endpoint.lua $(1)/usr/share/oui/rpc/mptcp_endpoint.lua
endef

$(eval $(call BuildPackage,$(PKG_NAME)))
