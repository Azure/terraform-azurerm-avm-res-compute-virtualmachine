moved {
  from = azurerm_managed_disk.this
  to   = azapi_resource.this_data_disk
}

resource "azapi_resource" "this_data_disk" {
  for_each = var.data_disk_managed_disks

  location            = var.location
  name                = each.value.name
  parent_id           = local.data_disk_parent_ids[each.key]
  type                = var.resource_types.compute_disks
  body                = local.data_disk_bodies[each.key]
  ignore_body_changes = length(var.ignore_body_changes.compute_disks) > 0 ? var.ignore_body_changes.compute_disks : null
  # ARM can return resource IDs in a different case than they were sent (for example
  # properties.encryption.diskEncryptionSetId), and the previous azurerm behavior ignored that.
  ignore_casing = true
  replace_triggers_refs = [
    # The azurerm provider marks these attributes ForceNew, so editing one destroyed and recreated
    # the disk. Under AzAPI they are ordinary body members and would otherwise be planned as an
    # in-place update that ARM then rejects at apply time. Naming them here preserves the previous
    # behaviour and keeps the replacement visible in the plan. Lint requires the list to be
    # statically known, so it cannot be lifted into a local.
    "properties.creationData.createOption",
    "properties.creationData.storageAccountId",
    "properties.creationData.imageReference",
    "properties.creationData.galleryImageReference",
    "properties.creationData.sourceUri",
    "properties.creationData.sourceResourceId",
    "properties.creationData.uploadSizeBytes",
    "properties.creationData.logicalSectorSize",
    "properties.creationData.performancePlus",
    "properties.hyperVGeneration",
    "properties.securityProfile.securityType",
    "properties.securityProfile.secureVMDiskEncryptionSetId",
  ]
  response_export_values = ["properties.diskSizeBytes", "properties.uniqueId"]
  retry                  = var.retry
  tags                   = each.value.tags != null && each.value.tags != {} ? each.value.tags : local.tags

  dynamic "timeouts" {
    for_each = var.timeouts == null ? [] : [var.timeouts]

    content {
      create = timeouts.value.create
      delete = timeouts.value.delete
      read   = timeouts.value.read
      update = timeouts.value.update
    }
  }

  lifecycle {
    precondition {
      condition     = local.data_disk_parent_ids[each.key] != null
      error_message = "Unable to determine the subscription for data disk '${each.key}'. Set `parent_id` to the resource group resource ID, or supply `private_ip_subnet_resource_id` on at least one IP configuration so the subscription can be derived from it."
    }
    precondition {
      condition     = !(each.value.trusted_launch_enabled == true && each.value.security_type != null)
      error_message = "Data disk '${each.key}' sets both `trusted_launch_enabled` and `security_type`. ARM stores a single security type on the disk, so the two are mutually exclusive."
    }
  }
}

# The data disks are now members of the machine body rather than separate attachments. The disks
# are already attached in Azure, so Terraform only has to stop tracking these resources: the body
# it sends next describes the attachments that already exist. Destroying them instead would detach
# live disks from a running machine and immediately reattach them.
removed {
  from = azurerm_virtual_machine_data_disk_attachment.this_linux

  lifecycle {
    destroy = false
  }
}

removed {
  from = azurerm_virtual_machine_data_disk_attachment.this_windows

  lifecycle {
    destroy = false
  }
}

removed {
  from = azurerm_virtual_machine_data_disk_attachment.this_linux_existing

  lifecycle {
    destroy = false
  }
}

removed {
  from = azurerm_virtual_machine_data_disk_attachment.this_windows_existing

  lifecycle {
    destroy = false
  }
}

moved {
  from = azurerm_management_lock.this-disk
  to   = azurerm_management_lock.this_disk
}

moved {
  from = azurerm_management_lock.this_disk
  to   = azapi_resource.this_disk_lock
}

#configure resource locks on each Data Disk if the lock values are set. Set explicit dependencies on the attachments and vm's to ensure provisioning is complete prior to setting resource locks
resource "azapi_resource" "this_disk_lock" {
  for_each = { for disk, diskvalues in var.data_disk_managed_disks : disk => diskvalues if diskvalues.lock_level != null }

  name      = coalesce(each.value.lock_name, "${each.key}-lock")
  parent_id = azapi_resource.this_data_disk[each.key].id
  type      = var.resource_types.authorization_locks
  body = {
    properties = {
      level = each.value.lock_level
    }
  }
  ignore_body_changes    = length(var.ignore_body_changes.authorization_locks) > 0 ? var.ignore_body_changes.authorization_locks : null
  response_export_values = []
  retry                  = var.retry

  dynamic "timeouts" {
    for_each = var.timeouts == null ? [] : [var.timeouts]

    content {
      create = timeouts.value.create
      delete = timeouts.value.delete
      read   = timeouts.value.read
      update = timeouts.value.update
    }
  }

  # Apply the lock after, and remove it before, everything it covers. See time_sleep.lock_removal.
  depends_on = [time_sleep.lock_removal]
}

moved {
  from = azurerm_management_lock.this_os_disk
  to   = azapi_resource.this_os_disk_lock
}

#configure a resource lock on the OS Disk if the lock values are set. The OS Disk is an inline block on the virtual
#machine resource, so the lock is scoped to the disk id read back off the created virtual machine. The dependencies
#ensure the disk is fully provisioned before a lock is applied, since a ReadOnly lock blocks subsequent writes.
resource "azapi_resource" "this_os_disk_lock" {
  count = var.os_disk.lock_level != null ? 1 : 0

  name      = coalesce(var.os_disk.lock_name, "${var.name}-os-disk-lock")
  parent_id = local.os_disk_resource_id
  type      = var.resource_types.authorization_locks
  body = {
    properties = {
      level = var.os_disk.lock_level
      notes = local.interface_lock_notes[var.os_disk.lock_level]
    }
  }
  ignore_body_changes    = length(var.ignore_body_changes.authorization_locks) > 0 ? var.ignore_body_changes.authorization_locks : null
  response_export_values = []
  retry                  = var.retry

  dynamic "timeouts" {
    for_each = var.timeouts == null ? [] : [var.timeouts]

    content {
      create = timeouts.value.create
      delete = timeouts.value.delete
      read   = timeouts.value.read
      update = timeouts.value.update
    }
  }

  lifecycle {
    # The OS disk's ID is read back off the virtual machine. It only changes when the machine is
    # replaced, but it is unknown in any plan that creates or refreshes
    # terraform_data.virtual_machine_assigned_values, such as switching the system-assigned identity
    # on or off, and an unknown parent_id would replace the lock. Keep the recorded scope, and
    # replace the lock when the machine is replaced instead.
    ignore_changes       = [parent_id]
    replace_triggered_by = [terraform_data.virtual_machine_assigned_values.triggers_replace.virtual_machine_id]
  }
  # Apply the lock after, and remove it before, everything it covers. See time_sleep.lock_removal.
  depends_on = [time_sleep.lock_removal]
}

moved {
  from = azurerm_role_assignment.disks
  to   = azapi_resource.disks_role_assignments
}

#assign permissions to the virtual machine if enabled and role assignments included
resource "azapi_resource" "disks_role_assignments" {
  for_each = local.disks_role_assignments

  name                 = module.avm_utl_interfaces.role_assignments_azapi["disk-${each.key}"].name
  parent_id            = azapi_resource.this_data_disk[each.value.disk_key].id
  type                 = var.resource_types.authorization_role_assignments
  body                 = module.avm_utl_interfaces.role_assignments_azapi["disk-${each.key}"].body
  ignore_body_changes  = length(var.ignore_body_changes.authorization_role_assignments) > 0 ? var.ignore_body_changes.authorization_role_assignments : null
  ignore_casing        = true
  ignore_null_property = true
  # Azure cannot change the principal or role definition of an existing role assignment, and the
  # azurerm resource treated every input as ForceNew. See local.role_assignments_replace_triggers.
  replace_triggers_external_values = local.role_assignments_replace_triggers["disk-${each.key}"]
  response_export_values           = []
  retry                            = var.retry

  dynamic "timeouts" {
    for_each = var.timeouts == null ? [] : [var.timeouts]

    content {
      create = timeouts.value.create
      delete = timeouts.value.delete
      read   = timeouts.value.read
      update = timeouts.value.update
    }
  }

  lifecycle {
    # ARM requires a GUID name. AzureRM generated a random one that configuration cannot observe, so
    # a fresh GUID is computed here and would force replacement. Replacement is not merely a brief
    # permissions gap: deleting a role assignment scoped to a resource that carries a CanNotDelete
    # lock fails with ScopeLocked, which aborts the upgrade partway through. Keep whatever name the
    # assignment already has; the value is an opaque identifier that no consumer should need to set.
    ignore_changes = [name]

    precondition {
      condition     = strcontains(lower(local.interface_role_assignments["disk-${each.key}"].role_definition_id_or_name), local.role_definition_resource_substring)
      error_message = "The role definition `${local.role_assignments_requested["disk-${each.key}"].role_definition_id_or_name}` was not found at the virtual machine's resource group. Use the name of a role definition that can be assigned there, or the role definition's resource ID."
    }
  }
}
