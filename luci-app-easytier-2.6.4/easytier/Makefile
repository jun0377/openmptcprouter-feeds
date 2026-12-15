include $(TOPDIR)/rules.mk
-include $(dir $(lastword $(MAKEFILE_LIST)))../version.mk

PKG_NAME:=easytier
PKG_VERSION:=$(or $(EASYTIER_VERSION),2.6.4)

ifeq ($(ARCH),mipsel)
	APP_ARCH:=mipsel
endif
ifeq ($(ARCH),mips)
	APP_ARCH:=mips
endif
ifeq ($(ARCH),arm)
	APP_ARCH:=arm
endif
ifeq ($(BOARD),kirkwood)
	APP_ARCH:=arm
endif
ifeq ($(ARCH),armv7)
	APP_ARCH:=armv7
endif
ifeq ($(ARCH),aarch64)
	APP_ARCH:=aarch64
endif
ifeq ($(ARCH),arm64)
	APP_ARCH:=aarch64
endif
ifeq ($(ARCH),armv8)
	APP_ARCH:=aarch64
endif
ifeq ($(ARCH),x86_64)
	APP_ARCH:=x86_64
endif

PKG_BUILD_DIR:=$(BUILD_DIR)/$(PKG_NAME)-$(PKG_VERSION)

include $(INCLUDE_DIR)/package.mk

RSTRIP:=:

define Package/$(PKG_NAME)
	SECTION:=net
	CATEGORY:=Network
	TITLE:=A simple, decentralized mesh VPN with WireGuard support.
	DEPENDS:=@(x86_64||arm||aarch64||mipsel||mips) +kmod-tun
	URL:=https://github.com/EasyTier/EasyTier
	MENU:=1
endef

define Package/$(PKG_NAME)/description
  A simple, decentralized mesh VPN with WireGuard support.
endef

define Package/$(PKG_NAME)/config
	config EASYTIER_INCLUDE_WEBCONSOLE
		bool "Include Web Console (easytier-web)"
		depends on PACKAGE_$(PKG_NAME)
		depends on !(mips || mipsel)
		default y
		help
		  Install the easytier-web web console.
endef

EASYTIER_ZIP:=easytier-linux-$(APP_ARCH)-v$(PKG_VERSION).zip
EASYTIER_URL:=https://github.com/EasyTier/EasyTier/releases/download/v$(PKG_VERSION)/$(EASYTIER_ZIP)

# 优先使用离线包: OpenWrt 的 dl 目录(本项目指向 submodules/dl/dl, 由 build.sh 把 dl2 链接进来);
# 缺失时兜底检查 dl2, 仍缺失才下载到 dl2(若不存在则下载到 DL_DIR)
define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
	if [ ! -f $(PKG_BUILD_DIR)/easytier-core ]; then \
		ZIP="$(DL_DIR)/$(EASYTIER_ZIP)"; \
		if [ ! -f "$$ZIP" ]; then \
			ZIP="$(DL_DIR)/../dl2/$(EASYTIER_ZIP)"; \
		fi; \
		if [ ! -f "$$ZIP" ]; then \
			if [ -d "$(DL_DIR)/../dl2" ]; then \
				ZIP="$(DL_DIR)/../dl2/$(EASYTIER_ZIP)"; \
			else \
				ZIP="$(DL_DIR)/$(EASYTIER_ZIP)"; \
			fi; \
			echo "Downloading $(EASYTIER_URL)"; \
			wget "$(EASYTIER_URL)" -O "$$ZIP" || { rm -f "$$ZIP"; exit 1; }; \
		else \
			echo "Using offline package $$ZIP"; \
		fi; \
		unzip -o -j "$$ZIP" -d $(PKG_BUILD_DIR); \
	fi
endef

define Build/Compile
endef

define Package/$(PKG_NAME)/install
	$(INSTALL_DIR) $(1)/usr/bin
	$(CP) $(PKG_BUILD_DIR)/easytier-core $(1)/usr/bin/
	chmod 0755 $(1)/usr/bin/easytier-core
	$(CP) $(PKG_BUILD_DIR)/easytier-cli $(1)/usr/bin/
	chmod 0755 $(1)/usr/bin/easytier-cli
ifdef CONFIG_EASYTIER_INCLUDE_WEBCONSOLE
	$(CP) $(PKG_BUILD_DIR)/easytier-web-embed $(1)/usr/bin/easytier-web
	chmod 0755 $(1)/usr/bin/easytier-web
endif
endef

$(eval $(call BuildPackage,$(PKG_NAME)))
