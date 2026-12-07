//
//  CreateManagerView.swift
//  Project Planner
//
//  Created by Assistant on 23/10/2025.
//

import SwiftUI

struct CreateManagerView: View {
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var notificationService: NotificationService
    @EnvironmentObject var userStore: UserStore
    @Environment(\.dismiss) private var dismiss
    
    @State private var managerFirstName = ""
    @State private var managerLastName = ""
    @State private var managerEmail = ""
    @State private var managerMobileNumber = ""
    @State private var managerDepartment = ""
    @State private var managerNotes = ""
    @State private var tradePresetRaw = StaffTradeType.electrician.rawValue
    @State private var tradeCustomText = ""
    @State private var isLoading = false
    @State private var errorMessage: String?
    
    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 20) {
                    // Header
                    VStack(spacing: 10) {
                        PPIconTile(symbol: "person.crop.square.badge.plus", family: .people, size: 72, lifted: true)
                            .padding(.bottom, 4)
                        
                        Text("Create New Manager")
                            .font(.system(.largeTitle, design: .rounded))
                            .fontWeight(.bold)
                        
                        Text("Add a new manager to your organisation.")
                            .font(.body)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.top, 20)
                    
                    // Form
                    VStack(spacing: 15) {
                        TextField("First Name *", text: $managerFirstName)
                            .accessibilityIdentifier("createManager.firstName")
                            .textFieldStyle(.roundedBorder)
                        
                        TextField("Last Name *", text: $managerLastName)
                            .accessibilityIdentifier("createManager.lastName")
                            .textFieldStyle(.roundedBorder)
                        
                        TextField("Email *", text: $managerEmail)
                            .accessibilityIdentifier("createManager.email")
                            .textFieldStyle(.roundedBorder)
                            .keyboardType(.emailAddress)
                            .autocapitalization(.none)
                        
                        TextField("Mobile Number *", text: $managerMobileNumber)
                            .accessibilityIdentifier("createManager.mobileNumber")
                            .textFieldStyle(.roundedBorder)
                            .keyboardType(.phonePad)
                        
                        StaffTradeTypeFormSection(
                            presetRaw: $tradePresetRaw,
                            customText: $tradeCustomText,
                            title: "Trade type *",
                            footnote: "Required. Choose Other to enter a custom trade."
                        )
                        
                        TextField("Department (Optional)", text: $managerDepartment)
                            .accessibilityIdentifier("createManager.departmentOptional")
                            .textFieldStyle(.roundedBorder)
                        
                        TextField("Notes (Optional)", text: $managerNotes, axis: .vertical)
                            .accessibilityIdentifier("createManager.notesOptional")
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(3...6)
                    }
                    .padding(16)
                    .background(
                        PPColor.card,
                        in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous)
                    )
                    .padding(.horizontal, PPMetrics.screenGutter)
                    
                    // Error Message
                    if let errorMessage = errorMessage {
                        Text(errorMessage)
                            .foregroundColor(PPColor.danger)
                            .padding(.horizontal)
                    }
                    
                    // Create Button
                    Button("Create Manager") {
                        createManager()
                    }
                    .accessibilityIdentifier("createManager.createManager")
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(PPColor.brand)
                    .disabled(isLoading || !isFormValid)
                    .padding()
                }
            }
            .background(PPColor.page.ignoresSafeArea())
            .ppNavyNavigationBar()
            .navigationTitle("New Manager")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(true)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") {
                        dismiss()
                    }
                        .accessibilityIdentifier("createManager.cancel")
                }
            }
        }
    }
    
    private var isFormValid: Bool {
        !managerFirstName.isEmpty &&
        !managerLastName.isEmpty &&
        !managerEmail.isEmpty &&
        !managerMobileNumber.isEmpty &&
        StaffTradeTypeFormSection.isValid(presetRaw: tradePresetRaw, customText: tradeCustomText)
    }
    
    private func createManager() {
        isLoading = true
        errorMessage = nil
        
        let tp = tradePresetRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let tc = tradeCustomText.trimmingCharacters(in: .whitespacesAndNewlines)
        let manager = Manager(
            firstName: managerFirstName,
            lastName: managerLastName,
            email: managerEmail,
            mobileNumber: managerMobileNumber,
            department: managerDepartment.isEmpty ? nil : managerDepartment,
            notes: managerNotes.isEmpty ? nil : managerNotes,
            tradeTypePreset: tp.isEmpty ? nil : tp,
            tradeTypeCustom: tc.isEmpty ? nil : tc
        )
        
        Task {
            // A failed save keeps this screen open with the reason; nobody is told a manager was added.
            guard await operativeStore.addManager(manager) else {
                let message = operativeStore.errorMessage ?? "The manager was not added. Try again."
                await MainActor.run {
                    isLoading = false
                    errorMessage = message
                    Feedback.saved(false)
                }
                return
            }
            
            // Send notification
            let creatorName = userStore.currentUser?.fullName ?? userStore.currentUser?.email ?? "Unknown User"
            await notificationService.notifyManagerCreated(
                managerId: manager.id,
                managerName: manager.fullName,
                createdBy: creatorName
            )
            
            await MainActor.run {
                isLoading = false
                dismiss()
                Feedback.saved(true)
            }
        }
    }
}

#Preview {
    CreateManagerView()
        .environmentObject(OperativeStore())
}











