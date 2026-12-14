terraform {
  required_version = ">= 1.5.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
  }

  # State is stored in Azure Blob Storage (the S3 bucket equivalent).
  # The pipeline passes the storage details at `terraform init`.
  backend "azurerm" {}
}

# ==================== VARIABLES ====================

# >>> CREDENTIALS: the pipeline sets this from the AZURE_SUBSCRIPTION_ID secret.
# Locally: az account show --query id -o tsv
variable "subscription_id" {
  type    = string
  default = "00000000-0000-0000-0000-000000000000" # <-- REPLACE for local runs
}

variable "location" {
  type    = string
  default = "swedencentral"
}

variable "name_prefix" {
  type    = string
  default = "main-terraform"
}

variable "admin_username" {
  type    = string
  default = "azureuser"
}

# >>> The pipeline derives this from the SSH_PRIVATE_KEY secret.
# Locally: create a key with `ssh-keygen -t ed25519` and point to the .pub file.
variable "ssh_public_key_path" {
  type    = string
  default = "~/.ssh/id_ed25519.pub"
}

# >>> Your public IP, e.g. "203.0.113.10/32". Do not leave 0.0.0.0/0 in real use.
variable "ssh_cidr" {
  type    = string
  default = "0.0.0.0/0"
}

# Needed to reach the VM from the internet. Keep true so the pipeline can SSH in.
variable "assign_public_ip" {
  type    = bool
  default = true
}

# ==================== PROVIDER / AUTH ====================

# Authentication: the pipeline logs in with azure/login (OIDC).
# Locally, run `az login` first.
provider "azurerm" {
  features {}
  subscription_id = var.subscription_id
}

# ==================== NETWORK ====================

resource "azurerm_resource_group" "main" {
  name     = "${var.name_prefix}-rg"
  location = var.location
}

resource "azurerm_virtual_network" "main" {
  name                = "${var.name_prefix}-vnet"
  address_space       = ["10.0.0.0/16"]
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
}

resource "azurerm_subnet" "main" {
  name                 = "${var.name_prefix}-subnet"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = ["10.0.1.0/24"]
}

resource "azurerm_public_ip" "main" {
  count               = var.assign_public_ip ? 1 : 0
  name                = "${var.name_prefix}-pip"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  allocation_method   = "Static"
  sku                 = "Standard"
}

# Same rules as your AWS security group: HTTP, HTTPS, SSH
resource "azurerm_network_security_group" "main" {
  name                = "${var.name_prefix}-nsg"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name

  security_rule {
    name                       = "HTTP"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "80"
    source_address_prefix      = "0.0.0.0/0"
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "HTTPS"
    priority                   = 110
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "443"
    source_address_prefix      = "0.0.0.0/0"
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "SSH"
    priority                   = 120
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "22"
    source_address_prefix      = var.ssh_cidr
    destination_address_prefix = "*"
  }
}

resource "azurerm_network_interface" "main" {
  name                = "${var.name_prefix}-nic"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name

  ip_configuration {
    name                          = "internal"
    subnet_id                     = azurerm_subnet.main.id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = var.assign_public_ip ? azurerm_public_ip.main[0].id : null
  }
}

resource "azurerm_network_interface_security_group_association" "main" {
  network_interface_id      = azurerm_network_interface.main.id
  network_security_group_id = azurerm_network_security_group.main.id
}

# ==================== VIRTUAL MACHINE ====================
# State lives in Blob Storage, so re-running `apply` sees that the VM
# already exists and does NOT create a second one.

resource "azurerm_linux_virtual_machine" "main" {
  name                = "${var.name_prefix}-vm"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location

  # Bpsv2 series, B2pts v2 (2 vCPU, 1 GiB RAM, Arm64).
  # Need more memory? Use "Standard_B2ps_v2" (4 GiB).
  size = "Standard_B2pts_v2"

  admin_username                  = var.admin_username
  disable_password_authentication = true

  admin_ssh_key {
    username   = var.admin_username
    public_key = file(pathexpand(var.ssh_public_key_path))
  }

  network_interface_ids = [azurerm_network_interface.main.id]

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "StandardSSD_LRS"
  }

  # Latest Ubuntu LTS (24.04), ARM64 build. Required because Bpsv2 is Arm-based.
  source_image_reference {
    publisher = "Canonical"
    offer     = "ubuntu-24_04-lts"
    sku       = "server-arm64"
    version   = "latest"
  }

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [source_image_reference] # don't rebuild when a newer image appears
  }
}

# ==================== OUTPUTS ====================

output "created_subnet_id" {
  value = azurerm_subnet.main.id
}

output "vm_public_ip" {
  value = var.assign_public_ip ? azurerm_public_ip.main[0].ip_address : null
}

output "ssh_command" {
  value = var.assign_public_ip ? "ssh ${var.admin_username}@${azurerm_public_ip.main[0].ip_address}" : "No public IP assigned"
}
